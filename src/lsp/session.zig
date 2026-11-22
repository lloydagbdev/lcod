//! The conversation with a language server, as a state machine with no I/O: messages the server sent go in (`receive`), messages to
//! send come out (`takeOutgoing`), and what the server said about documents (diagnostics) is kept until it is taken. The process
//! and its pipes are `transport.zig`; `client.zig` joins the two. Keeping this apart is what lets the protocol be tested without
//! a server.
//!
//! What it speaks, for now: the handshake (`initialize`, `initialized`), the document lifecycle with full-text sync (`didOpen`,
//! `didChange`, `didSave`, `didClose`), diagnostics (`publishDiagnostics`), completion, hover, definition, references, formatting,
//! code actions, and `shutdown` and `exit`. It answers the server's own requests with an empty result, so a server that asks for
//! configuration or to create a progress token does not wait for us. A code action that is only a command, or that would need
//! `codeAction/resolve`, is not kept: this client has no way to run or resolve it.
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

/// The answer to one hover request.
pub const Hover = struct {
    id: i64,
    /// What the server says about the place, as plain lines: Markdown code fences are dropped (their lines are kept), several parts are
    /// joined with a newline. Empty when the server has nothing there (a `null` result, an error, empty contents). Owned.
    text: []u8,

    pub fn deinit(h: *Hover, gpa: std.mem.Allocator) void {
        gpa.free(h.text);
    }
};

/// A place in a file the server pointed at: the file as a URI and where in it (0-based, in the session's encoding).
pub const Place = struct {
    uri: []u8,
    line: usize,
    col: usize,
};

/// The answer to one definition request.
pub const Definition = struct {
    id: i64,
    /// In the order sent; empty when there is none (a `null` result, an error, an empty list). Each owned.
    places: []Place,

    pub fn deinit(d: *Definition, gpa: std.mem.Allocator) void {
        for (d.places) |p| gpa.free(p.uri);
        gpa.free(d.places);
    }
};

/// One symbol of a document, as the answer to a `textDocument/documentSymbol` request names it: the name, the protocol's
/// `SymbolKind` number (0 when the server gave none), and where the name starts (0-based, in the session's encoding).
pub const Symbol = struct {
    name: []u8,
    kind: u8,
    line: usize,
    col: usize,
};

/// The answer to one document-symbol request: every symbol flattened in the order of the text, depth first (a child right after its
/// parent). Empty when the server has none (a `null` result, an error, an empty list).
pub const Symbols = struct {
    id: i64,
    symbols: []Symbol,

    pub fn deinit(s: *Symbols, gpa: std.mem.Allocator) void {
        for (s.symbols) |sym| gpa.free(sym.name);
        gpa.free(s.symbols);
    }
};

/// One symbol of the whole workspace, as the answer to a `workspace/symbol` request names it: the name, the protocol's
/// `SymbolKind` number (0 when the server gave none), the document it is in as a URI, and where the name starts (0-based in the
/// session's encoding; 0:0 when the server gave no range).
pub const WorkspaceSymbol = struct {
    name: []u8,
    kind: u8,
    uri: []u8,
    line: usize,
    col: usize,
};

/// The answer to one workspace-symbol request, in the order the server sent them. Empty when the server has none (a `null` result,
/// an error, an empty list).
pub const WorkspaceSymbols = struct {
    id: i64,
    symbols: []WorkspaceSymbol,

    pub fn deinit(s: *WorkspaceSymbols, gpa: std.mem.Allocator) void {
        for (s.symbols) |sym| {
            gpa.free(sym.name);
            gpa.free(sym.uri);
        }
        gpa.free(s.symbols);
    }
};

/// One edit of a document: replace the range with `new_text`. Positions are 0-based lines and columns in the session's encoding.
pub const TextEdit = struct {
    start_line: usize,
    start_col: usize,
    end_line: usize,
    end_col: usize,
    new_text: []u8,
};

/// The edits for one document.
pub const FileEdits = struct {
    uri: []u8,
    edits: []TextEdit,
};

/// The answer to a request that edits documents (formatting). `files` is empty for a `null` result, an empty list, or an error; for an error `message` is the
/// server's message (owned), else it is empty.
pub const EditReply = struct {
    id: i64,
    files: []FileEdits,
    message: []u8,

    pub fn deinit(r: *EditReply, gpa: std.mem.Allocator) void {
        for (r.files) |f| {
            gpa.free(f.uri);
            for (f.edits) |e| gpa.free(e.new_text);
            gpa.free(f.edits);
        }
        gpa.free(r.files);
        gpa.free(r.message);
    }
};

/// One code action a server offers, as far as this client can run it: only an action that carries its edit (`edit`, a `WorkspaceEdit`, read like a rename's answer); an
/// action that is only a command (`command`, run by `workspace/executeCommand`) is not kept, since this client does not run commands.
pub const CodeAction = struct {
    title: []u8,
    /// The action's `kind` (`quickfix`, `refactor.extract`, `source.fixAll`, ...); empty when the server gave none.
    kind: []u8,
    /// `isPreferred`.
    preferred: bool,
    /// The edits, one `FileEdits` per document, as in a rename's answer.
    files: []FileEdits,

    pub fn deinit(a: *CodeAction, gpa: std.mem.Allocator) void {
        gpa.free(a.title);
        gpa.free(a.kind);
        for (a.files) |f| {
            gpa.free(f.uri);
            for (f.edits) |e| gpa.free(e.new_text);
            gpa.free(f.edits);
        }
        gpa.free(a.files);
    }
};

/// The answer to a `textDocument/codeAction` request: the actions that carry an edit, in the order the server sent them. `actions` is empty for `null`, an empty list or an
/// error; for an error `message` is the server's message (owned), else it is empty.
pub const CodeActionReply = struct {
    id: i64,
    actions: []CodeAction,
    message: []u8,

    pub fn deinit(r: *CodeActionReply, gpa: std.mem.Allocator) void {
        for (r.actions) |*a| a.deinit(gpa);
        gpa.free(r.actions);
        gpa.free(r.message);
    }
};

/// What a server says it can do in its `initialize` answer (`capabilities`): a provider that is `true` or an object counts, `false` or missing
/// does not. (An empty options object may arrive as an empty array through `std.json`: that counts too, see `provider`.)
pub const Features = struct {
    completion: bool = false,
    hover: bool = false,
    definition: bool = false,
    references: bool = false,
    rename: bool = false,
    formatting: bool = false,
    range_formatting: bool = false,
    code_actions: bool = false,
    symbols: bool = false,
    workspace_symbols: bool = false,
    implementations: bool = false,
    type_definition: bool = false,
};

/// Whether a `*Provider` capability is advertised: `true` or an object counts; `false`, `null` and a missing key do not.
fn provider(v: ?proto.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .bool => |b| b,
        .object => true,
        else => false,
    };
}

/// What the `capabilities` of an `initialize` answer advertise.
fn featuresOf(caps: proto.Value) Features {
    return .{
        .completion = provider(proto.get(caps, "completionProvider")),
        .hover = provider(proto.get(caps, "hoverProvider")),
        .definition = provider(proto.get(caps, "definitionProvider")),
        .references = provider(proto.get(caps, "referencesProvider")),
        .rename = provider(proto.get(caps, "renameProvider")),
        .formatting = provider(proto.get(caps, "documentFormattingProvider")),
        .range_formatting = provider(proto.get(caps, "documentRangeFormattingProvider")),
        .code_actions = provider(proto.get(caps, "codeActionProvider")),
        .symbols = provider(proto.get(caps, "documentSymbolProvider")),
        .workspace_symbols = provider(proto.get(caps, "workspaceSymbolProvider")),
        .implementations = provider(proto.get(caps, "implementationProvider")),
        .type_definition = provider(proto.get(caps, "typeDefinitionProvider")),
    };
}

pub const Session = struct {
    gpa: std.mem.Allocator,
    state: State = .starting,
    encoding: Encoding = .utf16,
    /// What the server advertised in its `initialize` answer (`Features`); all false until it has answered.
    features: Features = .{},
    /// The server has answered `initialize` (it was ready at some time): a dead session that was is a server that went away, one that was not is one that failed to start.
    was_ready: bool = false,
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
    /// The same for hover and definition requests.
    pending_hovers: std.ArrayList(i64) = .empty,
    hovers: std.ArrayList(Hover) = .empty,
    pending_definitions: std.ArrayList(i64) = .empty,
    definitions: std.ArrayList(Definition) = .empty,
    /// Document symbol requests that have not been answered yet, and the answers not taken yet (`takeSymbols`).
    pending_symbols: std.ArrayList(i64) = .empty,
    symbol_replies: std.ArrayList(Symbols) = .empty,
    /// Workspace symbol requests that have not been answered yet, and the answers not taken yet (`takeWorkspaceSymbols`).
    pending_workspace_symbols: std.ArrayList(i64) = .empty,
    workspace_symbol_replies: std.ArrayList(WorkspaceSymbols) = .empty,
    /// Requests that answer with edits (formatting, rename): the id and the document it was asked for (an answer does not name it); the answers not taken yet.
    pending_edits: std.ArrayList(PendingEdit) = .empty,
    edit_replies: std.ArrayList(EditReply) = .empty,
    /// Code action requests that have not been answered yet, and the answers not taken yet (`takeCodeActions`).
    pending_code_actions: std.ArrayList(i64) = .empty,
    code_action_replies: std.ArrayList(CodeActionReply) = .empty,

    const PendingEdit = struct { id: i64, uri: []u8 };
    /// A file being built for an `EditReply`, before it becomes a `FileEdits`: several entries for one URI are merged here.
    const PendingFile = struct { uri: []u8, edits: std.ArrayList(TextEdit) };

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
        s.pending_hovers.deinit(s.gpa);
        for (s.hovers.items) |*h| h.deinit(s.gpa);
        s.hovers.deinit(s.gpa);
        s.pending_definitions.deinit(s.gpa);
        for (s.definitions.items) |*d| d.deinit(s.gpa);
        s.definitions.deinit(s.gpa);
        s.pending_symbols.deinit(s.gpa);
        for (s.symbol_replies.items) |*r| r.deinit(s.gpa);
        s.symbol_replies.deinit(s.gpa);
        s.pending_workspace_symbols.deinit(s.gpa);
        for (s.workspace_symbol_replies.items) |*r| r.deinit(s.gpa);
        s.workspace_symbol_replies.deinit(s.gpa);
        for (s.pending_edits.items) |p| s.gpa.free(p.uri);
        s.pending_edits.deinit(s.gpa);
        for (s.edit_replies.items) |*r| r.deinit(s.gpa);
        s.edit_replies.deinit(s.gpa);
        s.pending_code_actions.deinit(s.gpa);
        for (s.code_action_replies.items) |*r| r.deinit(s.gpa);
        s.code_action_replies.deinit(s.gpa);
    }

    /// Queues a `textDocument/formatting` request for the whole document and returns its id. `tab_size` and `insert_spaces` are the formatting options
    /// the server is told.
    pub fn requestFormatting(s: *Session, uri: []const u8, tab_size: u8, insert_spaces: bool) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        try s.pending_edits.append(s.gpa, .{ .id = id, .uri = owned_uri });
        errdefer _ = s.pending_edits.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/formatting", .{
            .textDocument = .{ .uri = uri },
            .options = .{ .tabSize = tab_size, .insertSpaces = insert_spaces },
        }));
        return id;
    }

    /// Queues a `textDocument/rangeFormatting` request for the range from (`start_line`, `start_col`) to (`end_line`, `end_col`) (positions as for hover; the end is
    /// exclusive) and returns its id. The options and the answer are those of `requestFormatting`: take the edits with `takeEdits(id)`.
    pub fn requestRangeFormatting(s: *Session, uri: []const u8, start_line: usize, start_col: usize, end_line: usize, end_col: usize, tab_size: u8, insert_spaces: bool) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        try s.pending_edits.append(s.gpa, .{ .id = id, .uri = owned_uri });
        errdefer _ = s.pending_edits.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/rangeFormatting", .{
            .textDocument = .{ .uri = uri },
            .range = .{
                .start = .{ .line = start_line, .character = start_col },
                .end = .{ .line = end_line, .character = end_col },
            },
            .options = .{ .tabSize = tab_size, .insertSpaces = insert_spaces },
        }));
        return id;
    }

    /// Queues a `textDocument/codeAction` request for the range from (`start_line`, `start_col`) to (`end_line`, `end_col`) (positions as for hover; a caret is an empty range)
    /// and returns its id. The request carries `context: {diagnostics: []}` (this client does not send the diagnostics yet) and no `only` filter. Take the answer with
    /// `takeCodeActions(id)`, cancel with `cancelCodeActions(id)`.
    pub fn requestCodeActions(s: *Session, uri: []const u8, start_line: usize, start_col: usize, end_line: usize, end_col: usize) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_code_actions.append(s.gpa, id);
        errdefer _ = s.pending_code_actions.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/codeAction", .{
            .textDocument = .{ .uri = uri },
            .range = .{
                .start = .{ .line = start_line, .character = start_col },
                .end = .{ .line = end_line, .character = end_col },
            },
            .context = .{ .diagnostics = &[_]proto.Value{} },
        }));
        return id;
    }

    /// The answer to code action request `id`, removed from the session; the caller deinits it. Null while it has not come.
    pub fn takeCodeActions(s: *Session, id: i64) ?CodeActionReply {
        for (s.code_action_replies.items, 0..) |r, i| {
            if (r.id == id) return s.code_action_replies.orderedRemove(i);
        }
        return null;
    }

    /// Forgets code action request `id`: an answer that comes later is ignored, and one already stored is freed.
    pub fn cancelCodeActions(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_code_actions.items, id)) |i| {
            _ = s.pending_code_actions.orderedRemove(i);
            return;
        }
        if (s.takeCodeActions(id)) |taken| {
            var r = taken;
            r.deinit(s.gpa);
        }
    }

    /// Queues a `textDocument/references` request (position as for hover; the declaration is included) and returns its id. The answer is a list of places, the shape
    /// of a definition's: take it with `takeDefinition(id)`, cancel it with `cancelDefinition(id)`.
    pub fn requestReferences(s: *Session, uri: []const u8, line: usize, col: usize) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_definitions.append(s.gpa, id);
        errdefer _ = s.pending_definitions.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/references", .{
            .textDocument = .{ .uri = uri },
            .position = .{ .line = line, .character = col },
            .context = .{ .includeDeclaration = true },
        }));
        return id;
    }

    /// Queues a `textDocument/rename` request (position as for hover) and returns its id. The answer is an `EditReply` (`takeEdits`) with the edits of every
    /// document the server changes, from a `WorkspaceEdit`: its `changes` (uri -> edits) and its `documentChanges` (a list of `{textDocument: {uri}, edits}`; entries
    /// that are file operations - create, rename, delete - are skipped). An `error` has no files and its `message`; a `null` result no files and no message.
    pub fn requestRename(s: *Session, uri: []const u8, line: usize, col: usize, new_name: []const u8) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        try s.pending_edits.append(s.gpa, .{ .id = id, .uri = owned_uri });
        errdefer _ = s.pending_edits.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/rename", .{
            .textDocument = .{ .uri = uri },
            .position = .{ .line = line, .character = col },
            .newName = new_name,
        }));
        return id;
    }

    /// The answer to the edit request `id`, removed from the session; the caller deinits it. Null while it has not come. A formatting answer is a
    /// `FileEdits` for the document asked about (its uri as asked), whose edits are in the order sent; a rename answer is one `FileEdits` per
    /// document in the `WorkspaceEdit`. `null`, an empty list and an `error` have no files. Entries that are not edits (no range, no text) are skipped.
    pub fn takeEdits(s: *Session, id: i64) ?EditReply {
        for (s.edit_replies.items, 0..) |r, i| {
            if (r.id == id) return s.edit_replies.orderedRemove(i);
        }
        return null;
    }

    /// Forgets edit request `id` (superseded or given up on): an answer that comes later is ignored, and one already stored is freed.
    pub fn cancelEdits(s: *Session, id: i64) void {
        for (s.pending_edits.items, 0..) |p, i| {
            if (p.id != id) continue;
            s.gpa.free(p.uri);
            _ = s.pending_edits.orderedRemove(i);
            return;
        }
        if (s.takeEdits(id)) |taken| {
            var r = taken;
            r.deinit(s.gpa);
        }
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
                    // Plain text, not `$1` placeholders: we have no snippet engine to expand them.
                    .completion = .{ .completionItem = .{ .snippetSupport = false } },
                    // Both are shown as they come; Markdown fences are dropped when the text is shown.
                    .hover = .{ .contentFormat = .{ "plaintext", "markdown" } },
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
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_completions.append(s.gpa, id);
        errdefer _ = s.pending_completions.pop();
        if (trigger) |ch| {
            try s.queue(try proto.message(s.gpa, id, "textDocument/completion", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = line, .character = col },
                .context = .{ .triggerKind = 2, .triggerCharacter = &[1]u8{ch} },
            }));
        } else {
            try s.queue(try proto.message(s.gpa, id, "textDocument/completion", .{
                .textDocument = .{ .uri = uri },
                .position = .{ .line = line, .character = col },
                .context = .{ .triggerKind = 1 },
            }));
        }
        return id;
    }

    /// The answer to request `id`, removed from the session; the caller deinits it. Null while it has not come. A reply that is
    /// `null`, or an error, is an answer with no items.
    pub fn takeCompletion(s: *Session, id: i64) ?Completion {
        for (s.completions.items, 0..) |c, i| {
            if (c.id == id) return s.completions.orderedRemove(i);
        }
        return null;
    }

    /// Forgets completion request `id` (it was superseded or given up on): removes it from the pending list, so an answer that comes
    /// later is ignored, and frees an answer already stored for it.
    pub fn cancelCompletion(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_completions.items, id)) |i| {
            _ = s.pending_completions.orderedRemove(i);
            return;
        }
        if (s.takeCompletion(id)) |taken| {
            var c = taken;
            c.deinit(s.gpa);
        }
    }

    // ---- hover and definition ----

    /// Queues a `textDocument/hover` request for `line` and `col` (0-based, in the session's encoding) and returns its id. The `initialize`
    /// request already says plain text and Markdown are understood (`hover.contentFormat`).
    pub fn requestHover(s: *Session, uri: []const u8, line: usize, col: usize) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_hovers.append(s.gpa, id);
        errdefer _ = s.pending_hovers.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/hover", .{
            .textDocument = .{ .uri = uri },
            .position = .{ .line = line, .character = col },
        }));
        return id;
    }

    /// The answer to hover request `id`, removed from the session; the caller deinits it. Null while it has not come.
    pub fn takeHover(s: *Session, id: i64) ?Hover {
        for (s.hovers.items, 0..) |h, i| {
            if (h.id == id) return s.hovers.orderedRemove(i);
        }
        return null;
    }

    /// Forgets hover request `id` (it was superseded or given up on): removes it from the pending list, so an answer that comes later is
    /// ignored, and frees an answer already stored for it.
    pub fn cancelHover(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_hovers.items, id)) |i| {
            _ = s.pending_hovers.orderedRemove(i);
            return;
        }
        if (s.takeHover(id)) |taken| {
            var h = taken;
            h.deinit(s.gpa);
        }
    }

    /// Queues a `textDocument/definition` request (same arguments) and returns its id.
    pub fn requestDefinition(s: *Session, uri: []const u8, line: usize, col: usize) !i64 {
        return s.requestPlace("textDocument/definition", uri, line, col);
    }

    /// Queues a `textDocument/typeDefinition` request (same arguments) and returns its id. The answer has the shape of a
    /// definition's: take it with `takeDefinition(id)`, cancel it with `cancelDefinition(id)`.
    pub fn requestTypeDefinition(s: *Session, uri: []const u8, line: usize, col: usize) !i64 {
        return s.requestPlace("textDocument/typeDefinition", uri, line, col);
    }

    /// Queues a `textDocument/implementation` request (same arguments) and returns its id. Its answer may be a `Location`, a list
    /// of them or `LocationLink`s, read exactly as a definition's: take it with `takeDefinition(id)`, cancel it with
    /// `cancelDefinition(id)`.
    pub fn requestImplementation(s: *Session, uri: []const u8, line: usize, col: usize) !i64 {
        return s.requestPlace("textDocument/implementation", uri, line, col);
    }

    /// Queues a request for places under a position (`definition`, `typeDefinition` and `implementation` differ only in the
    /// method) and returns its id.
    fn requestPlace(s: *Session, method: []const u8, uri: []const u8, line: usize, col: usize) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_definitions.append(s.gpa, id);
        errdefer _ = s.pending_definitions.pop();
        try s.queue(try proto.message(s.gpa, id, method, .{
            .textDocument = .{ .uri = uri },
            .position = .{ .line = line, .character = col },
        }));
        return id;
    }

    /// The answer to definition request `id`, removed from the session; the caller deinits it. Null while it has not come.
    pub fn takeDefinition(s: *Session, id: i64) ?Definition {
        for (s.definitions.items, 0..) |d, i| {
            if (d.id == id) return s.definitions.orderedRemove(i);
        }
        return null;
    }

    /// Forgets definition request `id` (it was superseded or given up on): removes it from the pending list, so an answer that comes
    /// later is ignored, and frees an answer already stored for it.
    pub fn cancelDefinition(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_definitions.items, id)) |i| {
            _ = s.pending_definitions.orderedRemove(i);
            return;
        }
        if (s.takeDefinition(id)) |taken| {
            var d = taken;
            d.deinit(s.gpa);
        }
    }

    // ---- document symbols ----

    /// Queues a `textDocument/documentSymbol` request for `uri` and returns its id. The answer is a flat list in text order, from
    /// either shape a server sends: hierarchical `DocumentSymbol`s (their `children` follow their parent, depth first) or flat
    /// `SymbolInformation`s. Take it with `takeSymbols(id)`, cancel it with `cancelSymbols(id)`.
    pub fn requestSymbols(s: *Session, uri: []const u8) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_symbols.append(s.gpa, id);
        errdefer _ = s.pending_symbols.pop();
        try s.queue(try proto.message(s.gpa, id, "textDocument/documentSymbol", .{
            .textDocument = .{ .uri = uri },
        }));
        return id;
    }

    /// The answer to symbol request `id`, removed from the session; the caller deinits it. Null while it has not come.
    pub fn takeSymbols(s: *Session, id: i64) ?Symbols {
        for (s.symbol_replies.items, 0..) |r, i| {
            if (r.id == id) return s.symbol_replies.orderedRemove(i);
        }
        return null;
    }

    /// Forgets symbol request `id` (it was superseded or given up on): removes it from the pending list, so an answer that comes
    /// later is ignored, and frees an answer already stored for it.
    pub fn cancelSymbols(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_symbols.items, id)) |i| {
            _ = s.pending_symbols.orderedRemove(i);
            return;
        }
        if (s.takeSymbols(id)) |taken| {
            var r = taken;
            r.deinit(s.gpa);
        }
    }

    // ---- workspace symbols ----

    /// Queues a `workspace/symbol` request for `query` and returns its id. The answer is a flat list of symbols, each with its own
    /// document; both shapes servers send are read (`SymbolInformation` and `WorkspaceSymbol`). Take it with
    /// `takeWorkspaceSymbols(id)`, cancel it with `cancelWorkspaceSymbols(id)`.
    pub fn requestWorkspaceSymbols(s: *Session, query: []const u8) !i64 {
        const id = s.next_id;
        s.next_id += 1;
        try s.pending_workspace_symbols.append(s.gpa, id);
        errdefer _ = s.pending_workspace_symbols.pop();
        try s.queue(try proto.message(s.gpa, id, "workspace/symbol", .{
            .query = query,
        }));
        return id;
    }

    /// The answer to workspace symbol request `id`, removed from the session; the caller deinits it. Null while it has not come.
    pub fn takeWorkspaceSymbols(s: *Session, id: i64) ?WorkspaceSymbols {
        for (s.workspace_symbol_replies.items, 0..) |r, i| {
            if (r.id == id) return s.workspace_symbol_replies.orderedRemove(i);
        }
        return null;
    }

    /// Forgets workspace symbol request `id` (it was superseded or given up on): removes it from the pending list, so an answer that
    /// comes later is ignored, and frees an answer already stored for it.
    pub fn cancelWorkspaceSymbols(s: *Session, id: i64) void {
        if (std.mem.indexOfScalar(i64, s.pending_workspace_symbols.items, id)) |i| {
            _ = s.pending_workspace_symbols.orderedRemove(i);
            return;
        }
        if (s.takeWorkspaceSymbols(id)) |taken| {
            var r = taken;
            r.deinit(s.gpa);
        }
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
        if (reply_id == .integer) {
            if (std.mem.indexOfScalar(i64, s.pending_completions.items, reply_id.integer)) |i| {
                var c = try s.parseCompletion(reply_id.integer, msg);
                errdefer c.deinit(s.gpa);
                _ = s.pending_completions.orderedRemove(i);
                try s.completions.append(s.gpa, c);
                return;
            }
            if (std.mem.indexOfScalar(i64, s.pending_hovers.items, reply_id.integer)) |i| {
                var h = try s.parseHover(reply_id.integer, msg);
                errdefer h.deinit(s.gpa);
                _ = s.pending_hovers.orderedRemove(i);
                try s.hovers.append(s.gpa, h);
                return;
            }
            if (std.mem.indexOfScalar(i64, s.pending_definitions.items, reply_id.integer)) |i| {
                var d = try s.parseDefinition(reply_id.integer, msg);
                errdefer d.deinit(s.gpa);
                _ = s.pending_definitions.orderedRemove(i);
                try s.definitions.append(s.gpa, d);
                return;
            }
            if (std.mem.indexOfScalar(i64, s.pending_symbols.items, reply_id.integer)) |i| {
                var r = try s.parseSymbols(reply_id.integer, msg);
                errdefer r.deinit(s.gpa);
                _ = s.pending_symbols.orderedRemove(i);
                try s.symbol_replies.append(s.gpa, r);
                return;
            }
            if (std.mem.indexOfScalar(i64, s.pending_workspace_symbols.items, reply_id.integer)) |i| {
                var r = try s.parseWorkspaceSymbols(reply_id.integer, msg);
                errdefer r.deinit(s.gpa);
                _ = s.pending_workspace_symbols.orderedRemove(i);
                try s.workspace_symbol_replies.append(s.gpa, r);
                return;
            }
            if (std.mem.indexOfScalar(i64, s.pending_code_actions.items, reply_id.integer)) |i| {
                var r = try s.parseCodeActions(reply_id.integer, msg);
                errdefer r.deinit(s.gpa);
                _ = s.pending_code_actions.orderedRemove(i);
                try s.code_action_replies.append(s.gpa, r);
                return;
            }
            if (pendingEditAt(s, reply_id.integer)) |i| {
                // the answer does not name the document: the request does
                const uri = s.pending_edits.items[i].uri;
                var r = try s.parseEdits(reply_id.integer, uri, msg);
                errdefer r.deinit(s.gpa);
                s.gpa.free(s.pending_edits.items[i].uri);
                _ = s.pending_edits.orderedRemove(i);
                try s.edit_replies.append(s.gpa, r);
                return;
            }
        }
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
            s.features = featuresOf(c);
        }
        s.state = .ready;
        s.was_ready = true;
        try s.queue(try proto.message(s.gpa, null, "initialized", proto.empty));
    }

    fn freeItem(gpa: std.mem.Allocator, it: CompletionItem) void {
        gpa.free(it.label);
        gpa.free(it.detail);
        gpa.free(it.filter_text);
        gpa.free(it.new_text);
    }

    /// The reply `msg` as a `Completion` whose id is `id`, everything owned. A `null` result, a missing one, or an `error` is an
    /// answer with no items; so is a result of any shape but an array or a `CompletionList`.
    fn parseCompletion(s: *Session, id: i64, msg: proto.Value) !Completion {
        // `sortText` is only for the order; keep it beside the items until the sort, then drop it.
        const Entry = struct { key: []const u8, item: CompletionItem };
        var entries: std.ArrayList(Entry) = .empty;
        errdefer {
            for (entries.items) |e| freeItem(s.gpa, e.item);
            entries.deinit(s.gpa);
        }

        var is_incomplete = false;
        var items: []const proto.Value = &.{};
        if (proto.get(msg, "error") == null) {
            if (proto.get(msg, "result")) |result| {
                if (result == .array) {
                    items = result.array.items;
                } else if (result == .object) {
                    if (proto.get(result, "isIncomplete")) |v| is_incomplete = v == .bool and v.bool;
                    if (proto.get(result, "items")) |v| {
                        if (v == .array) items = v.array.items;
                    }
                }
            }
        }

        for (items) |item| {
            const label = proto.getString(item, "label") orelse continue;
            const detail = proto.getString(item, "detail") orelse "";
            const filter_text = proto.getString(item, "filterText") orelse label;
            var new_text: []const u8 = label;
            if (proto.getString(item, "insertText")) |t| new_text = t;

            var has_range = false;
            var start_line: usize = 0;
            var start_col: usize = 0;
            var end_line: usize = 0;
            var end_col: usize = 0;
            if (proto.get(item, "textEdit")) |edit| {
                if (proto.getString(edit, "newText")) |t| new_text = t;
                // A plain edit has `range`; an `InsertReplaceEdit` has `insert` and `replace`, and the insert one is what goes in.
                const range = proto.get(edit, "range") orelse proto.get(edit, "insert");
                if (range) |r| {
                    if (proto.get(r, "start")) |a| {
                        if (proto.get(r, "end")) |b| {
                            has_range = true;
                            start_line = @intCast(@max(0, proto.getInt(a, "line") orelse 0));
                            start_col = @intCast(@max(0, proto.getInt(a, "character") orelse 0));
                            end_line = @intCast(@max(0, proto.getInt(b, "line") orelse 0));
                            end_col = @intCast(@max(0, proto.getInt(b, "character") orelse 0));
                        }
                    }
                }
            }

            const owned_label = try s.gpa.dupe(u8, label);
            errdefer s.gpa.free(owned_label);
            const owned_detail = try s.gpa.dupe(u8, detail);
            errdefer s.gpa.free(owned_detail);
            const owned_filter = try s.gpa.dupe(u8, filter_text);
            errdefer s.gpa.free(owned_filter);
            const owned_new = try s.gpa.dupe(u8, new_text);
            errdefer s.gpa.free(owned_new);
            try entries.append(s.gpa, .{
                .key = proto.getString(item, "sortText") orelse label,
                .item = .{
                    .label = owned_label,
                    .kind = @intCast(std.math.clamp(proto.getInt(item, "kind") orelse 0, 0, 255)),
                    .detail = owned_detail,
                    .filter_text = owned_filter,
                    .new_text = owned_new,
                    .has_range = has_range,
                    .start_line = start_line,
                    .start_col = start_col,
                    .end_line = end_line,
                    .end_col = end_col,
                },
            });
        }

        // Stable: items with the same sortText stay in the order the server sent them.
        std.sort.insertion(Entry, entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);

        const out = try s.gpa.alloc(CompletionItem, entries.items.len);
        errdefer s.gpa.free(out);
        for (entries.items, 0..) |e, i| out[i] = e.item;
        entries.deinit(s.gpa);
        return .{ .id = id, .is_incomplete = is_incomplete, .items = out };
    }

    /// The reply `msg` as a `Hover` whose id is `id`, everything owned. A `null` result, a missing one, an `error`, or contents of
    /// any shape but a string, an object or an array is an answer with an empty text.
    fn parseHover(s: *Session, id: i64, msg: proto.Value) !Hover {
        var raw: std.ArrayList(u8) = .empty;
        errdefer raw.deinit(s.gpa);

        if (proto.get(msg, "error") == null) {
            if (proto.get(msg, "result")) |result| {
                if (proto.get(result, "contents")) |contents| {
                    if (contents == .array) {
                        for (contents.array.items, 0..) |part, i| {
                            if (i != 0) try raw.append(s.gpa, '\n');
                            try raw.appendSlice(s.gpa, hoverText(part));
                        }
                    } else try raw.appendSlice(s.gpa, hoverText(contents));
                }
            }
        }

        const text = try stripFences(s.gpa, raw.items);
        raw.deinit(s.gpa);
        return .{ .id = id, .text = text };
    }

    /// The text of one `MarkupContent` (`kind`, `value`) or `MarkedString` (a plain string, or `language` and `value`); empty for
    /// anything else.
    fn hoverText(v: proto.Value) []const u8 {
        if (v == .string) return v.string;
        if (v == .object) return proto.getString(v, "value") orelse "";
        return "";
    }

    /// `text` with the Markdown code-fence lines dropped (the lines between are kept) and no trailing newline; owned.
    fn stripFences(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "```")) continue;
            if (!first) try out.append(gpa, '\n');
            try out.appendSlice(gpa, line);
            first = false;
        }
        while (out.items.len > 0 and out.items[out.items.len - 1] == '\n') out.shrinkRetainingCapacity(out.items.len - 1);
        return out.toOwnedSlice(gpa);
    }

    /// The reply `msg` as a `Definition` whose id is `id`, everything owned. A `null` result, a missing one, an `error`, or an
    /// empty list is an answer with no places.
    fn parseDefinition(s: *Session, id: i64, msg: proto.Value) !Definition {
        var places: std.ArrayList(Place) = .empty;
        errdefer {
            for (places.items) |p| s.gpa.free(p.uri);
            places.deinit(s.gpa);
        }

        if (proto.get(msg, "error") == null) {
            if (proto.get(msg, "result")) |result| {
                if (result == .array) {
                    for (result.array.items) |item| try s.appendPlace(&places, item);
                } else if (result == .object) try s.appendPlace(&places, result);
            }
        }
        return .{ .id = id, .places = try places.toOwnedSlice(s.gpa) };
    }

    /// Adds the place `item` names to `places`: a `Location` (`uri`, `range`), or a `LocationLink` (`targetUri`, and the start of
    /// its `targetSelectionRange`, else its `targetRange`). Anything else, or one naming no place, is skipped.
    fn appendPlace(s: *Session, places: *std.ArrayList(Place), item: proto.Value) !void {
        var uri: ?[]const u8 = null;
        var range: ?proto.Value = null;
        if (proto.getString(item, "targetUri")) |u| {
            uri = u;
            range = proto.get(item, "targetSelectionRange") orelse proto.get(item, "targetRange");
        } else if (proto.getString(item, "uri")) |u| {
            uri = u;
            range = proto.get(item, "range");
        }
        const target = uri orelse return;
        const r = range orelse return;
        const start = proto.get(r, "start") orelse return;
        const owned_uri = try s.gpa.dupe(u8, target);
        errdefer s.gpa.free(owned_uri);
        try places.append(s.gpa, .{
            .uri = owned_uri,
            .line = @intCast(@max(0, proto.getInt(start, "line") orelse 0)),
            .col = @intCast(@max(0, proto.getInt(start, "character") orelse 0)),
        });
    }

    /// The reply `msg` as a `Symbols` whose id is `id`, everything owned. A `null` result, a missing one, an `error`, or a result of
    /// any shape but an array is an answer with no symbols. Both answer shapes are read: a hierarchical `DocumentSymbol` (`name`,
    /// `kind`, `selectionRange`, `children`) and a flat `SymbolInformation` (`name`, `kind`, `location.range`). Depth first, in the
    /// order of the arrays. An entry without a name is skipped, one without a range is at 0:0, one without a kind has kind 0.
    fn parseSymbols(s: *Session, id: i64, msg: proto.Value) !Symbols {
        var out: std.ArrayList(Symbol) = .empty;
        errdefer {
            for (out.items) |sym| s.gpa.free(sym.name);
            out.deinit(s.gpa);
        }
        if (proto.get(msg, "error") == null) {
            if (proto.get(msg, "result")) |result| {
                if (result == .array) try s.appendSymbols(&out, result.array.items);
            }
        }
        return .{ .id = id, .symbols = try out.toOwnedSlice(s.gpa) };
    }

    /// Adds the document symbols `items` to `out`, in order, each before its `children` (depth first). A `DocumentSymbol` takes the
    /// start of its `selectionRange` (the name), else of its `range`; a `SymbolInformation` the start of its `location.range`.
    /// Entries that are not objects, or that name no symbol, are skipped; nothing here can fail but memory.
    fn appendSymbols(s: *Session, out: *std.ArrayList(Symbol), items: []const proto.Value) !void {
        for (items) |item| {
            if (item != .object) continue;
            const name = proto.getString(item, "name") orelse continue;

            var range: ?proto.Value = proto.get(item, "selectionRange");
            if (range == null) {
                if (proto.get(item, "location")) |loc| range = proto.get(loc, "range");
            }
            if (range == null) range = proto.get(item, "range");
            var line: usize = 0;
            var col: usize = 0;
            if (range) |r| {
                if (proto.get(r, "start")) |start| {
                    line = @intCast(@max(0, proto.getInt(start, "line") orelse 0));
                    col = @intCast(@max(0, proto.getInt(start, "character") orelse 0));
                }
            }

            const owned_name = try s.gpa.dupe(u8, name);
            out.append(s.gpa, .{
                .name = owned_name,
                .kind = @intCast(std.math.clamp(proto.getInt(item, "kind") orelse 0, 0, 255)),
                .line = line,
                .col = col,
            }) catch |err| {
                s.gpa.free(owned_name);
                return err;
            };
            if (proto.get(item, "children")) |kids| {
                if (kids == .array) try s.appendSymbols(out, kids.array.items);
            }
        }
    }

    /// The reply `msg` as a `WorkspaceSymbols` whose id is `id`, everything owned. A `null` result, a missing one, an `error`, or a
    /// result of any shape but an array is an answer with no symbols. Both answer shapes are read: `SymbolInformation` (`name`,
    /// `kind`, `location.uri` and `location.range`) and `WorkspaceSymbol` (the same, with a `location` that may name only a URI). An
    /// entry without a name or a location is skipped, one without a range is at 0:0, one without a kind has kind 0.
    fn parseWorkspaceSymbols(s: *Session, id: i64, msg: proto.Value) !WorkspaceSymbols {
        var out: std.ArrayList(WorkspaceSymbol) = .empty;
        errdefer {
            for (out.items) |sym| {
                s.gpa.free(sym.name);
                s.gpa.free(sym.uri);
            }
            out.deinit(s.gpa);
        }
        if (proto.get(msg, "error") == null) {
            if (proto.get(msg, "result")) |result| {
                if (result == .array) {
                    for (result.array.items) |item| try s.appendWorkspaceSymbol(&out, item);
                }
            }
        }
        return .{ .id = id, .symbols = try out.toOwnedSlice(s.gpa) };
    }

    /// Adds the workspace symbol `item` to `out`: a `SymbolInformation` or `WorkspaceSymbol` (`name`, `kind`, `location`), where the
    /// location has a `uri` and may have a `range`. Entries that are not objects, or that name no symbol or no document, are
    /// skipped; nothing here can fail but memory.
    fn appendWorkspaceSymbol(s: *Session, out: *std.ArrayList(WorkspaceSymbol), item: proto.Value) !void {
        if (item != .object) return;
        const name = proto.getString(item, "name") orelse return;
        const location = proto.get(item, "location") orelse return;
        const uri = proto.getString(location, "uri") orelse return;

        var line: usize = 0;
        var col: usize = 0;
        if (proto.get(location, "range")) |range| {
            if (proto.get(range, "start")) |start| {
                line = @intCast(@max(0, proto.getInt(start, "line") orelse 0));
                col = @intCast(@max(0, proto.getInt(start, "character") orelse 0));
            }
        }

        const owned_name = try s.gpa.dupe(u8, name);
        errdefer s.gpa.free(owned_name);
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        try out.append(s.gpa, .{
            .name = owned_name,
            .kind = @intCast(std.math.clamp(proto.getInt(item, "kind") orelse 0, 0, 255)),
            .uri = owned_uri,
            .line = line,
            .col = col,
        });
    }

    /// The index of pending edit request `id` in `pending_edits`, if it is there.
    fn pendingEditAt(s: *Session, id: i64) ?usize {
        for (s.pending_edits.items, 0..) |p, i| {
            if (p.id == id) return i;
        }
        return null;
    }

    /// The reply `msg` as an `EditReply` whose id is `id`, everything owned. A formatting answer is a list of edits for `uri`, the
    /// document asked about. A rename answer is a `WorkspaceEdit`: the edits of every document, from `documentChanges` when it is
    /// there, else from `changes`. A `null` result, a missing one, an `error`, or a result of any other shape is an answer with no
    /// files; entries that are not edits, or that name no document, are skipped.
    fn parseEdits(s: *Session, id: i64, uri: []const u8, msg: proto.Value) !EditReply {
        if (proto.get(msg, "error")) |errval| {
            const text = proto.getString(errval, "message") orelse "";
            return .{ .id = id, .files = &.{}, .message = try s.gpa.dupe(u8, text) };
        }

        var files: std.ArrayList(PendingFile) = .empty;
        var handed = false; // `finishFiles` owns the list once it is called
        errdefer if (!handed) freePendingFiles(s, &files, 0);
        if (proto.get(msg, "result")) |result| {
            switch (result) {
                .array => try s.appendFileEdits(&files, uri, result),
                .object => try s.appendWorkspaceEdit(&files, result),
                else => {},
            }
        }

        const message = try s.gpa.dupe(u8, "");
        errdefer s.gpa.free(message);
        handed = true;
        const out = try finishFiles(s, &files);
        return .{ .id = id, .files = out, .message = message };
    }

    /// The reply `msg` as a `CodeActionReply` whose id is `id`, everything owned. The result is an array of code actions; a `null`
    /// result, a missing one, an `error`, or a result of any other shape is an answer with no actions.
    fn parseCodeActions(s: *Session, id: i64, msg: proto.Value) !CodeActionReply {
        if (proto.get(msg, "error")) |errval| {
            const text = proto.getString(errval, "message") orelse "";
            return .{ .id = id, .actions = &.{}, .message = try s.gpa.dupe(u8, text) };
        }

        var actions: std.ArrayList(CodeAction) = .empty;
        errdefer {
            for (actions.items) |*a| a.deinit(s.gpa);
            actions.deinit(s.gpa);
        }
        if (proto.get(msg, "result")) |result| {
            if (result == .array) {
                for (result.array.items) |item| try s.appendCodeAction(&actions, item);
            }
        }
        const message = try s.gpa.dupe(u8, "");
        errdefer s.gpa.free(message);
        return .{ .id = id, .actions = try actions.toOwnedSlice(s.gpa), .message = message };
    }

    /// Adds the code action `item` to `actions` when it can be run from its own `edit`: an object with a string `title` and a
    /// `WorkspaceEdit` `edit` (read as a rename's answer: `appendWorkspaceEdit`). A `Command`-only entry, a bare `Command` (whose
    /// `command` is a string, not an object) and one without a title are skipped, as is one whose edit names no document.
    fn appendCodeAction(s: *Session, actions: *std.ArrayList(CodeAction), item: proto.Value) !void {
        const title = proto.getString(item, "title") orelse return;
        const edit = proto.get(item, "edit") orelse return;
        if (edit != .object) return;
        const kind = proto.getString(item, "kind") orelse "";
        const preferred = if (proto.get(item, "isPreferred")) |v| v == .bool and v.bool else false;

        var files: std.ArrayList(PendingFile) = .empty;
        var handed = false; // `finishFiles` owns the list once it is called
        errdefer if (!handed) freePendingFiles(s, &files, 0);
        try s.appendWorkspaceEdit(&files, edit);
        handed = true;
        const edits = try finishFiles(s, &files);
        errdefer freeFileEdits(s.gpa, edits);

        const owned_title = try s.gpa.dupe(u8, title);
        errdefer s.gpa.free(owned_title);
        const owned_kind = try s.gpa.dupe(u8, kind);
        errdefer s.gpa.free(owned_kind);
        try actions.append(s.gpa, .{
            .title = owned_title,
            .kind = owned_kind,
            .preferred = preferred,
            .files = edits,
        });
    }

    /// Frees the pending files `files[from..]` and the list itself.
    fn freePendingFiles(s: *Session, files: *std.ArrayList(PendingFile), from: usize) void {
        for (files.items[from..]) |*f| {
            s.gpa.free(f.uri);
            for (f.edits.items) |e| s.gpa.free(e.new_text);
            f.edits.deinit(s.gpa);
        }
        files.deinit(s.gpa);
    }

    /// Frees `files` and everything it owns.
    fn freeFileEdits(gpa: std.mem.Allocator, files: []FileEdits) void {
        for (files) |f| {
            gpa.free(f.uri);
            for (f.edits) |e| gpa.free(e.new_text);
            gpa.free(f.edits);
        }
        gpa.free(files);
    }

    /// Turns the files built by `appendFileEdits` into `FileEdits`, which own their URIs and edit arrays. `files` is emptied and
    /// deinitialized whatever happens: the caller must not free it after this is called.
    fn finishFiles(s: *Session, files: *std.ArrayList(PendingFile)) ![]FileEdits {
        const out = s.gpa.alloc(FileEdits, files.items.len) catch |err| {
            freePendingFiles(s, files, 0);
            return err;
        };
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |f| {
                s.gpa.free(f.uri);
                for (f.edits) |e| s.gpa.free(e.new_text);
                s.gpa.free(f.edits);
            }
            s.gpa.free(out);
            freePendingFiles(s, files, filled);
        }
        for (files.items, 0..) |*f, i| {
            const edits = try f.edits.toOwnedSlice(s.gpa);
            out[i] = .{ .uri = f.uri, .edits = edits };
            filled += 1;
        }
        files.deinit(s.gpa);
        return out;
    }

    /// Adds the documents of a `WorkspaceEdit` `result` to `files`: `documentChanges` when it is there (an array of
    /// `{textDocument: {uri}, edits}` entries; file operations, which have no `textDocument`, are skipped), else `changes` (an
    /// object of uri -> edits).
    fn appendWorkspaceEdit(s: *Session, files: *std.ArrayList(PendingFile), result: proto.Value) !void {
        if (proto.get(result, "documentChanges")) |changes| {
            if (changes == .array) {
                for (changes.array.items) |entry| {
                    const document = proto.get(entry, "textDocument") orelse continue;
                    const entry_uri = proto.getString(document, "uri") orelse continue;
                    const edits = proto.get(entry, "edits") orelse continue;
                    try s.appendFileEdits(files, entry_uri, edits);
                }
            }
            return; // when both are present, documentChanges is the one that counts
        }
        if (proto.get(result, "changes")) |changes| {
            if (changes != .object) return;
            const object = changes.object;
            for (object.keys(), object.values()) |key, value| try s.appendFileEdits(files, key, value);
        }
    }

    /// Adds `items` (an array of edits) for `uri` to `files`, merging into a file already there for the same URI. A value that
    /// is not an array, or that holds no good edit, adds nothing.
    fn appendFileEdits(s: *Session, files: *std.ArrayList(PendingFile), uri: []const u8, items: proto.Value) !void {
        if (items != .array) return;
        var edits: std.ArrayList(TextEdit) = .empty;
        errdefer {
            for (edits.items) |e| s.gpa.free(e.new_text);
            edits.deinit(s.gpa);
        }
        for (items.array.items) |item| try s.appendTextEdit(&edits, item);
        if (edits.items.len == 0) {
            edits.deinit(s.gpa);
            return;
        }
        for (files.items) |*f| {
            if (!proto.sameUri(f.uri, uri)) continue;
            try f.edits.appendSlice(s.gpa, edits.items);
            edits.deinit(s.gpa); // the edits belong to the file now
            return;
        }
        const owned_uri = try s.gpa.dupe(u8, uri);
        errdefer s.gpa.free(owned_uri);
        try files.append(s.gpa, .{ .uri = owned_uri, .edits = edits });
    }

    /// Adds `item` to `edits` when it is a `TextEdit`: a `range` whose ends have a `line` and a `character`, and a string `newText`.
    /// Anything else is skipped.
    fn appendTextEdit(s: *Session, edits: *std.ArrayList(TextEdit), item: proto.Value) !void {
        const range = proto.get(item, "range") orelse return;
        const start = proto.get(range, "start") orelse return;
        const end = proto.get(range, "end") orelse return;
        const start_line = proto.getInt(start, "line") orelse return;
        const start_col = proto.getInt(start, "character") orelse return;
        const end_line = proto.getInt(end, "line") orelse return;
        const end_col = proto.getInt(end, "character") orelse return;
        const text = proto.getString(item, "newText") orelse return;
        const owned = try s.gpa.dupe(u8, text);
        errdefer s.gpa.free(owned);
        try edits.append(s.gpa, .{
            .start_line = @intCast(@max(0, start_line)),
            .start_col = @intCast(@max(0, start_col)),
            .end_line = @intCast(@max(0, end_line)),
            .end_col = @intCast(@max(0, end_col)),
            .new_text = owned,
        });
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

fn replySymbols(s: *Session, id: i64, result_json: []const u8) !void {
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result_json });
    defer testing.allocator.free(body);
    try s.receive(body);
}

test "a symbols request names the document, and the hierarchical answer is flattened depth first" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try s.receive("{\"id\":1,\"result\":{\"capabilities\":{}}}");
    while (s.takeOutgoing()) |b| testing.allocator.free(b);

    const id = try s.requestSymbols("file:///proj/a.zig");
    try expectOut(&s, "\"method\":\"textDocument/documentSymbol\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\"}}");
    try testing.expect(s.takeSymbols(id) == null); // not answered yet

    try replySymbols(&s, id,
        \\[{"name":"main","kind":12,"range":{"start":{"line":1,"character":0},"end":{"line":1,"character":15}},
        \\"selectionRange":{"start":{"line":1,"character":3},"end":{"line":1,"character":7}},
        \\"children":[{"name":"inner","kind":12,
        \\"selectionRange":{"start":{"line":2,"character":7},"end":{"line":2,"character":12}}}]},
        \\{"name":"last","kind":12,
        \\"selectionRange":{"start":{"line":3,"character":3},"end":{"line":3,"character":7}}}]
    );
    var r = s.takeSymbols(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), r.symbols.len);
    const want = [_]struct { name: []const u8, kind: u8, line: usize, col: usize }{
        .{ .name = "main", .kind = 12, .line = 1, .col = 3 },
        .{ .name = "inner", .kind = 12, .line = 2, .col = 7 }, // the child right after its parent
        .{ .name = "last", .kind = 12, .line = 3, .col = 3 },
    };
    for (want, r.symbols) |w, sym| {
        try testing.expectEqualStrings(w.name, sym.name);
        try testing.expectEqual(w.kind, sym.kind);
        try testing.expectEqual(w.line, sym.line);
        try testing.expectEqual(w.col, sym.col);
    }
    try testing.expect(s.takeSymbols(id) == null); // taken once
}

test "the flat SymbolInformation answer is read from location.range" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const id = try s.requestSymbols("file:///proj/a.zig");
    try replySymbols(&s, id,
        \\[{"name":"std","kind":14,"location":{"uri":"file:///proj/a.zig","range":{"start":{"line":0,"character":6},"end":{"line":0,"character":9}}}},
        \\{"name":"main","kind":12,"location":{"uri":"file:///proj/a.zig","range":{"start":{"line":1,"character":3},"end":{"line":1,"character":7}}}}]
    );
    var r = s.takeSymbols(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.symbols.len);
    try testing.expectEqualStrings("std", r.symbols[0].name);
    try testing.expectEqual(@as(u8, 14), r.symbols[0].kind);
    try testing.expectEqual(@as(usize, 0), r.symbols[0].line);
    try testing.expectEqual(@as(usize, 6), r.symbols[0].col);
    try testing.expectEqualStrings("main", r.symbols[1].name);
    try testing.expectEqual(@as(usize, 1), r.symbols[1].line);
    try testing.expectEqual(@as(usize, 3), r.symbols[1].col);
}

test "a symbols answer that is null, empty, an error or garbage is no symbols, and no panic" {
    var s = Session.init(testing.allocator);
    defer s.deinit();

    const cases = [_][]const u8{
        "null", // nothing there
        "[]", // an empty list
        "{}", // not an array
        "[1,\"two\",null,true]", // not objects
        "[{\"kind\":12}]", // no name: skipped
        "[{\"name\":\"x\"}]", // no kind, no range: kind 0, at 0:0
    };
    for (cases) |case| {
        const id = try s.requestSymbols("file:///a.zig");
        try replySymbols(&s, id, case);
        var r = s.takeSymbols(id) orelse return error.NoAnswer;
        defer r.deinit(testing.allocator);
        if (std.mem.eql(u8, case, "[{\"name\":\"x\"}]")) {
            try testing.expectEqual(@as(usize, 1), r.symbols.len);
            try testing.expectEqualStrings("x", r.symbols[0].name);
            try testing.expectEqual(@as(u8, 0), r.symbols[0].kind);
            try testing.expectEqual(@as(usize, 0), r.symbols[0].line);
            try testing.expectEqual(@as(usize, 0), r.symbols[0].col);
        } else {
            try testing.expectEqual(@as(usize, 0), r.symbols.len);
        }
    }

    // an error, and an answer for a request nobody made, are not answers
    const err_id = try s.requestSymbols("file:///a.zig");
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-1,\"message\":\"x\"}}");
    const err = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-1,\"message\":\"no\"}}}}", .{err_id});
    defer testing.allocator.free(err);
    try s.receive(err);
    var e = s.takeSymbols(err_id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 0), e.symbols.len);
    e.deinit(testing.allocator);
}

test "a superseded symbols request is cancelled: its answer is ignored, and one already stored is freed" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    const first = try s.requestSymbols("file:///a.zig");
    const second = try s.requestSymbols("file:///a.zig");
    s.cancelSymbols(first);
    try testing.expectEqual(@as(usize, 1), s.pending_symbols.items.len);
    try replySymbols(&s, first, "[{\"name\":\"old\",\"kind\":12}]"); // too late: ignored
    try testing.expectEqual(@as(usize, 0), s.symbol_replies.items.len);
    try replySymbols(&s, second, "[{\"name\":\"new\",\"kind\":12}]");
    try testing.expectEqual(@as(usize, 0), s.pending_symbols.items.len);
    try testing.expectEqual(@as(usize, 1), s.symbol_replies.items.len);
    s.cancelSymbols(second); // a stored answer is freed
    try testing.expectEqual(@as(usize, 0), s.symbol_replies.items.len);
}

fn replyResult(s: *Session, id: i64, result_json: []const u8) !void {
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result_json });
    defer testing.allocator.free(body);
    try s.receive(body);
}

test "type definition and implementation requests name their methods, and both answer shapes are places" {
    var s = Session.init(testing.allocator);
    defer s.deinit();

    const td = try s.requestTypeDefinition("file:///proj/a.zig", 1, 2);
    try expectOut(&s, "\"method\":\"textDocument/typeDefinition\",\"params\":{\"textDocument\":{\"uri\":\"file:///proj/a.zig\"},\"position\":{\"line\":1,\"character\":2}}");
    try testing.expect(s.takeDefinition(td) == null);
    try replyResult(&s, td, "{\"uri\":\"file:///proj/b.zig\",\"range\":{\"start\":{\"line\":3,\"character\":1},\"end\":{\"line\":3,\"character\":5}}}");
    var d = s.takeDefinition(td) orelse return error.NoAnswer;
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), d.places.len);
    try testing.expectEqualStrings("file:///proj/b.zig", d.places[0].uri);
    try testing.expectEqual(@as(usize, 3), d.places[0].line);
    try testing.expectEqual(@as(usize, 1), d.places[0].col);

    const impl = try s.requestImplementation("file:///proj/a.zig", 0, 1);
    try expectOut(&s, "\"method\":\"textDocument/implementation\"");
    try replyResult(&s, impl, "[{\"uri\":\"file:///proj/a.zig\",\"range\":{\"start\":{\"line\":0,\"character\":4},\"end\":{\"line\":0,\"character\":12}}},{\"targetUri\":\"file:///proj/c.zig\",\"targetRange\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":8}},\"targetSelectionRange\":{\"start\":{\"line\":2,\"character\":2},\"end\":{\"line\":2,\"character\":10}}}]");
    var im = s.takeDefinition(impl) orelse return error.NoAnswer;
    defer im.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), im.places.len);
    try testing.expectEqualStrings("file:///proj/a.zig", im.places[0].uri);
    try testing.expectEqual(@as(usize, 0), im.places[0].line);
    try testing.expectEqual(@as(usize, 4), im.places[0].col);
    try testing.expectEqualStrings("file:///proj/c.zig", im.places[1].uri);
    try testing.expectEqual(@as(usize, 2), im.places[1].line);
    try testing.expectEqual(@as(usize, 2), im.places[1].col); // the selection range, as a definition's link
}

test "a workspace symbol request sends the query, and both answer shapes keep each symbol's own document" {
    var s = Session.init(testing.allocator);
    defer s.deinit();

    const id = try s.requestWorkspaceSymbols("ALPHA");
    try expectOut(&s, "\"method\":\"workspace/symbol\",\"params\":{\"query\":\"ALPHA\"}");
    try testing.expect(s.takeWorkspaceSymbols(id) == null); // not answered yet
    try replyResult(&s, id,
        \\[{"name":"alpha","kind":12,"location":{"uri":"file:///proj/a.zig","range":{"start":{"line":0,"character":3},"end":{"line":0,"character":8}}}},
        \\ {"name":"only_uri","kind":13,"location":{"uri":"file:///proj/b.zig"}}]
    );
    var r = s.takeWorkspaceSymbols(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.symbols.len);
    try testing.expectEqualStrings("alpha", r.symbols[0].name);
    try testing.expectEqual(@as(u8, 12), r.symbols[0].kind);
    try testing.expectEqualStrings("file:///proj/a.zig", r.symbols[0].uri);
    try testing.expectEqual(@as(usize, 0), r.symbols[0].line);
    try testing.expectEqual(@as(usize, 3), r.symbols[0].col);
    try testing.expectEqualStrings("only_uri", r.symbols[1].name);
    try testing.expectEqualStrings("file:///proj/b.zig", r.symbols[1].uri);
    try testing.expectEqual(@as(usize, 0), r.symbols[1].line); // no range: 0:0
    try testing.expectEqual(@as(usize, 0), r.symbols[1].col);
    try testing.expect(s.takeWorkspaceSymbols(id) == null); // taken once

    // null, an empty list, an error and garbage are answers with no symbols, and no panic
    const cases = [_][]const u8{ "null", "[]", "{}", "[1,\"two\",null,true]", "[{\"kind\":12}]", "[{\"name\":\"x\"}]" };
    for (cases) |case| {
        const cid = try s.requestWorkspaceSymbols("x");
        try replyResult(&s, cid, case);
        var a = s.takeWorkspaceSymbols(cid) orelse return error.NoAnswer;
        defer a.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), a.symbols.len);
    }
    const eid = try s.requestWorkspaceSymbols("x");
    const err = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-1,\"message\":\"no\"}}}}", .{eid});
    defer testing.allocator.free(err);
    try s.receive(err);
    var e = s.takeWorkspaceSymbols(eid) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 0), e.symbols.len);
    e.deinit(testing.allocator);

    // a superseded request is cancelled: a late answer is ignored, and a stored one is freed
    const first = try s.requestWorkspaceSymbols("a");
    const second = try s.requestWorkspaceSymbols("b");
    s.cancelWorkspaceSymbols(first);
    try testing.expectEqual(@as(usize, 1), s.pending_workspace_symbols.items.len);
    try replyResult(&s, first, "[]"); // too late: ignored
    try testing.expectEqual(@as(usize, 0), s.workspace_symbol_replies.items.len);
    try replyResult(&s, second, "[{\"name\":\"s\",\"kind\":12,\"location\":{\"uri\":\"file:///a\"}}]");
    try testing.expectEqual(@as(usize, 0), s.pending_workspace_symbols.items.len);
    try testing.expectEqual(@as(usize, 1), s.workspace_symbol_replies.items.len);
    s.cancelWorkspaceSymbols(second); // a stored answer is freed
    try testing.expectEqual(@as(usize, 0), s.workspace_symbol_replies.items.len);
}

test "the features the server advertises are kept: true and objects count, false and missing do not" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try testing.expect(!s.was_ready);
    try testing.expect(!s.features.hover);
    try s.begin("file:///proj");
    try s.receive(
        \\{"jsonrpc":"2.0","id":1,"result":{"capabilities":{"completionProvider":{"triggerCharacters":["."]},"hoverProvider":true,
        \\"definitionProvider":true,"referencesProvider":{"workDoneProgress":false},"renameProvider":false,"documentFormattingProvider":true,
        \\"documentRangeFormattingProvider":{},"codeActionProvider":{"codeActionKinds":["quickfix"]},"documentSymbolProvider":true,
        \\"workspaceSymbolProvider":false,"typeDefinitionProvider":true}}}
    );
    try testing.expectEqual(State.ready, s.state);
    try testing.expect(s.was_ready);
    try testing.expectEqual(Features{
        .completion = true,
        .hover = true,
        .definition = true,
        .references = true,
        .rename = false,
        .formatting = true,
        .range_formatting = true,
        .code_actions = true,
        .symbols = true,
        .workspace_symbols = false,
        .implementations = false, // missing
        .type_definition = true,
    }, s.features);
}

test "a server that advertises nothing has no features, and one that refuses to start never was ready" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try s.receive("{\"id\":1,\"result\":{\"capabilities\":{}}}");
    try testing.expect(s.was_ready);
    try testing.expectEqual(Features{}, s.features);

    var bad = Session.init(testing.allocator);
    defer bad.deinit();
    try bad.begin("file:///proj");
    try bad.receive("{\"id\":1,\"error\":{\"code\":-1,\"message\":\"no\"}}");
    try testing.expectEqual(State.dead, bad.state);
    try testing.expect(!bad.was_ready);
}
