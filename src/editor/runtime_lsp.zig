//! Language servers: their lifecycle and documents, completion, hover, go to definition and back, and the decorations their
//! diagnostics become. This holds that concern's state (`Runtime.lsp`) and its functions; `runtime.zig` keeps an alias for
//! each one it still calls, along with the note (`takeNote`/`setNote`), which is the runtime's own.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");
const lsp = @import("lsp");
const completion = @import("completion.zig");
const runtime_search = @import("runtime_search.zig");

/// A completion request that has gone to the server and not come back: which buffer, the id it got, the change-log number the text had
/// when it was asked, and where the word being completed starts (a byte offset in the text at that time).
/// A hover, definition, formatting (whole document or a range), references, rename or code action request in flight.
const PendingNav = struct {
    doc: core.BufferId,
    /// The document's language, which says which server's session the id belongs to (for a cancellation).
    lang: syntax.Lang,
    id: i64,
    /// The buffer's change-log number and caret when it was asked: the answer is dropped when the text has changed.
    seq: u64,
    caret: usize,
    asked: i96,
    /// The request is a type definition (it shares the definition slot and is handled the same, but says so when there is none).
    type_definition: bool = false,
};

/// The navigation requests that share a session's place lists (`definition`, `typeDefinition`, `references`, `implementation`) and the
/// ones with their own answer (`hover`, `symbols`, `workspace symbols`), for remembering which list a cancellation belongs to.
const NavKind = enum { hover, definition, references, implementations, symbols, workspace_symbols };

/// Where a jump to a definition came from.
const Jump = struct { buffer: core.BufferId, offset: usize };

const PendingCompletion = struct {
    doc: core.BufferId,
    /// The document's language, which says which server's session the id belongs to (for a cancellation).
    lang: syntax.Lang,
    id: i64,
    seq: u64,
    anchor: usize,
    /// When it was asked (monotonic nanoseconds), so one that never comes back is given up on.
    asked: i96,
};

/// The code actions the last answer kept: the reply (owned, with its edits) and the items `takeCodeActions` hands to a host, with the
/// document and change-log number they were made for and the encoding the positions in them are in.
const CodeActionList = struct {
    doc: core.BufferId,
    seq: u64,
    encoding: lsp.Encoding,
    reply: lsp.CodeActionReply,
    items: []core.CodeActionItem,
    /// Whether `takeCodeActions` has handed the items once.
    listed: bool = false,
};

/// One language server (per language), started when the first file of its language is open. `client` is null when it could not
/// be started (not installed) or has gone: it is not tried again.
const LspServer = struct {
    lang: syntax.Lang,
    client: ?*lsp.Client,
    /// The session answered `initialize` before its client went: the server ended, it did not fail to start.
    was_ready: bool = false,
    /// The first line the server wrote on its standard error before it died (cleaned by `saidLine`), owned here for the
    /// session: the health check borrows it. Empty until it dies (or when it said nothing).
    said: []u8 = &.{},
};

/// The health check's look at the `PATH` for one language: where the program is and how many copies are behind it (owned here,
/// remade by `Runtime.languageHealth`).
const PathAnswer = struct {
    first: ?[]u8 = null,
    others: usize = 0,
};

/// A buffer the language server of its language has been told about.
const LspDoc = struct {
    id: core.BufferId,
    lang: syntax.Lang,
    /// The buffer's path when the document was made: `save_as` (or a `set_root` that changes it) makes a new document, since the
    /// uri below cannot change.
    path: []u8,
    uri: []u8,
    /// The version the server last heard.
    version: i64 = 0,
    opened: bool = false,
    /// The text was not valid UTF-8 when it was last checked: a server is not told such text (JSON cannot carry it), and no
    /// request is made about it. Cleared when a later text is valid again.
    invalid: bool = false,
    /// The buffer's change-log number at the time of the last send: diagnostics are placed only while the text is still that.
    sent_seq: u64 = 0,
    /// When the buffer first differed from what the server heard, for the debounce.
    dirty_since: ?i96 = null,
    /// The texts of the diagnostics now shown (the decorations carry the index).
    messages: [][]u8 = &.{},
};

/// How long the text must be quiet before it is sent to the server: typing does not cost a full-text message per keystroke.
const lsp_quiet_ns: i96 = 150 * std.time.ns_per_ms;

pub fn languageId(lang: syntax.Lang) []const u8 {
    return syntax.info(lang).id;
}

/// Language servers: off unless the host turns them on (`FUGON_NO_LSP` in a host's environment keeps them off). The command to
/// start for each language can be replaced (`commands`); a language with none has no server.
pub const State = struct {
    enabled: bool = false,
    commands: std.EnumArray(syntax.Lang, ?[]const []const u8) = blk: {
        var commands = std.EnumArray(syntax.Lang, ?[]const []const u8).initUndefined();
        for (std.enums.values(syntax.Lang)) |lang| commands.set(lang, syntax.info(lang).server);
        break :blk commands;
    },
    /// A copy of the host's `PATH` (`configureServers`), owned by the host's arena: the health check looks there. Null when no
    /// PATH was given, and the probe cannot tell.
    path: ?[]const u8 = null,
    /// The languages whose command `FUGON_LSP_<NAME>` replaced (`configureServers`), for the health check's source.
    from_environment: std.EnumSet(syntax.Lang) = .empty,
    servers: std.ArrayList(LspServer) = .empty,
    /// Where each language's program is, as `languageHealth` last looked on the `PATH` (owned here: the returned health data
    /// borrows it).
    paths: std.EnumArray(syntax.Lang, PathAnswer) = std.EnumArray(syntax.Lang, PathAnswer).initFill(.{}),
    docs: std.ArrayList(LspDoc) = .empty,
    /// The completion request in flight, if any (a newer request replaces it).
    completion: ?PendingCompletion = null,
    /// Ask for completions while typing (`.auto_complete` switches it; off at first, not kept).
    auto_complete: bool = false,
    /// The hover and definition requests in flight (a newer one replaces it).
    hover: ?PendingNav = null,
    definition: ?PendingNav = null,
    /// The formatting request in flight, if any (a newer one replaces it): `.format` (the whole document) and `.format_selection`
    /// (a range) share it, and the answer is applied the same way (`takeFormatReply`).
    format: ?PendingNav = null,
    /// The buffer whose `file.save` waits for the formatting request in flight: the write is made when the answer is in, and not
    /// before (`formatThenSave`, `takeFormatReply`). One save waits at a time: the format request it waits for is one too.
    save_after_format: ?core.BufferId = null,
    /// The references request in flight, and the answer that has come and has not been taken (`takeReferences`).
    references: ?PendingNav = null,
    references_ready: ?core.SearchHits = null,
    /// The implementations request in flight, and the answer that has come and has not been taken (`takeImplementations`).
    implementations: ?PendingNav = null,
    implementations_ready: ?core.SearchHits = null,
    /// The document symbols request in flight, and the answer that has come and has not been taken (`takeSymbols`).
    symbols: ?PendingNav = null,
    symbols_ready: ?core.SearchHits = null,
    /// The workspace symbols request in flight, and the answer that has come and has not been taken (`takeWorkspaceSymbols`).
    workspace_symbols: ?PendingNav = null,
    workspace_symbols_ready: ?core.SearchHits = null,
    /// The rename request in flight, if any.
    rename: ?PendingNav = null,
    /// The code action request in flight, if any (a newer one replaces it), and the list its last answer kept (`takeCodeActions`,
    /// `applyCodeAction`).
    code_actions: ?PendingNav = null,
    code_actions_ready: ?CodeActionList = null,
    /// What the server said about the place under the caret, shown until the text or the caret changes: the text (owned, empty for none) and
    /// where it was said (buffer, caret, change-log number).
    hover_text: []u8 = &.{},
    hover_doc: ?core.BufferId = null,
    hover_caret: usize = 0,
    hover_seq: u64 = 0,
    /// Where the jumps to definitions came from, most recent last (`.definition_back` pops).
    jumps: std.ArrayList(Jump) = .empty,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        gpa.free(self.hover_text);
        if (self.references_ready) |h| runtime_search.freeHits(gpa, h);
        if (self.implementations_ready) |h| runtime_search.freeHits(gpa, h);
        if (self.symbols_ready) |h| runtime_search.freeHits(gpa, h);
        if (self.workspace_symbols_ready) |h| runtime_search.freeHits(gpa, h);
        if (self.code_actions_ready) |*list| {
            list.reply.deinit(gpa);
            gpa.free(list.items);
        }
        self.jumps.deinit(gpa);
        for (self.docs.items) |*d| freeDoc(gpa, d);
        self.docs.deinit(gpa);
        for (self.servers.items) |sv| {
            if (sv.client) |c| c.deinit();
            gpa.free(sv.said);
        }
        self.servers.deinit(gpa);
        for (&self.paths.values) |*p| if (p.first) |f| gpa.free(f);
    }

    /// Replaces what the health check knows about where `lang`'s program is (the old answer is freed; the new one is owned here).
    pub fn setPath(self: *State, gpa: std.mem.Allocator, lang: syntax.Lang, where_: lsp.program.Where) void {
        const slot = self.paths.getPtr(lang);
        if (slot.first) |f| gpa.free(f);
        slot.first = where_.first;
        slot.others = where_.others;
    }

    /// Where `lang`'s program is, as the last `languageHealth` found it; empty when it is not known.
    pub fn pathOf(self: *const State, lang: syntax.Lang) []const u8 {
        return if (self.paths.getPtrConst(lang).first) |f| f else "";
    }

    /// How many more programs of `lang`'s name are behind the one that runs on the `PATH`.
    pub fn otherCopiesOf(self: *const State, lang: syntax.Lang) usize {
        return self.paths.getPtrConst(lang).others;
    }

    /// What `lang`'s server wrote on its standard error before it died, cleaned; empty when it said nothing or has not died.
    pub fn saidOf(self: *const State, lang: syntax.Lang) []const u8 {
        for (self.servers.items) |sv| {
            if (sv.lang == lang) return sv.said;
        }
        return "";
    }
};

fn serverFor(rt: *Runtime, lang: syntax.Lang) Runtime.Error!?*lsp.Client {
    for (rt.lsp.servers.items) |sv| {
        if (sv.lang == lang) return sv.client;
    }
    const command = rt.lsp.commands.get(lang) orelse return null;
    // The host's PATH says which copy runs: the same one the health check names. Without a PATH the spawn decides as before;
    // with one, a program that is not there is not started at all (the inherited process PATH is not the host's).
    var argv = command;
    var resolved: ?[]const []const u8 = null;
    defer if (resolved) |a| rt.gpa.free(a);
    var where_: ?lsp.program.Where = null;
    defer if (where_) |w| w.deinit(rt.gpa);
    if (command.len > 0) {
        where_ = try lsp.program.whereIs(rt.gpa, rt.io, command[0], rt.lsp.path);
        if (where_.?.first) |first| {
            const words = try rt.gpa.alloc([]const u8, command.len);
            @memcpy(words, command);
            words[0] = first;
            argv = words;
            resolved = words;
        }
    }
    // started once; one that cannot be (not installed) is remembered as such
    const found = rt.lsp.path == null or (where_ != null and where_.?.first != null);
    const client: ?*lsp.Client = if (command.len == 0 or !found) null else lsp.Client.start(rt.gpa, rt.io, argv, rt.root, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    try rt.lsp.servers.append(rt.gpa, .{ .lang = lang, .client = client });
    return client;
}

fn freeDoc(gpa: std.mem.Allocator, d: *LspDoc) void {
    for (d.messages) |m| gpa.free(m);
    gpa.free(d.messages);
    gpa.free(d.path);
    gpa.free(d.uri);
}

/// The first line of what a program wrote on its standard error, as the health report shows it: cut at a line break, at most
/// `core.said_max` bytes (a cut inside a UTF-8 sequence goes back to the start of that character), every control byte (below
/// 0x20, and 0x7f) shown as `?` so a terminal escape cannot reach the screen, and trailing blanks taken off. Owned by `gpa`.
fn saidLine(gpa: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var line = text;
    if (std.mem.indexOfAny(u8, line, "\r\n")) |i| line = line[0..i];
    var n = @min(line.len, core.said_max);
    if (n < line.len) {
        // the byte at `n` would start the kept text: if it is a continuation, the character before it is not whole
        while (n > 0 and line[n] & 0xC0 == 0x80) n -= 1;
    }
    const kept = std.mem.trimEnd(u8, line[0..n], " \t");
    const out = try gpa.alloc(u8, kept.len);
    for (kept, out) |c, *o| o.* = if (c < 0x20 or c == 0x7f) '?' else c;
    return out;
}

fn docOf(rt: *Runtime, id: core.BufferId) ?*LspDoc {
    for (rt.lsp.docs.items) |*d| {
        if (d.id == id) return d;
    }
    return null;
}

/// The server hears of a save.
pub fn lspSaved(rt: *Runtime, id: core.BufferId) void {
    const doc = docOf(rt, id) orelse return;
    if (!doc.opened or doc.invalid) return;
    const client = serverClient(rt, doc.lang) orelse return;
    client.session.didSave(doc.uri) catch {};
}

fn serverClient(rt: *const Runtime, lang: syntax.Lang) ?*lsp.Client {
    for (rt.lsp.servers.items) |sv| {
        if (sv.lang == lang) return sv.client;
    }
    return null;
}

/// Forgets a completion request that was superseded or given up on, in the session of the server it went to.
fn cancelCompletionRequest(rt: *Runtime, pending: PendingCompletion) void {
    const client = serverClient(rt, pending.lang) orelse return;
    client.session.cancelCompletion(pending.id);
}

/// Forgets a hover, definition, references, implementation, symbols or workspace symbols request that was superseded or given up on,
/// in the session of the server it went to.
fn cancelNavRequest(rt: *Runtime, pending: PendingNav, kind: NavKind) void {
    const client = serverClient(rt, pending.lang) orelse return;
    switch (kind) {
        .hover => client.session.cancelHover(pending.id),
        .definition, .references, .implementations => client.session.cancelDefinition(pending.id),
        .symbols => client.session.cancelSymbols(pending.id),
        .workspace_symbols => client.session.cancelWorkspaceSymbols(pending.id),
    }
}

/// Forgets a formatting request that was superseded or given up on, in the session of the server it went to.
fn cancelFormatRequest(rt: *Runtime, pending: PendingNav) void {
    const client = serverClient(rt, pending.lang) orelse return;
    client.session.cancelEdits(pending.id);
}

/// Forgets a rename request that was superseded or given up on, in the session of the server it went to.
fn cancelRenameRequest(rt: *Runtime, pending: PendingNav) void {
    const client = serverClient(rt, pending.lang) orelse return;
    client.session.cancelEdits(pending.id);
}

/// Forgets a code action request that was superseded or given up on, in the session of the server it went to.
fn cancelCodeActionsRequest(rt: *Runtime, pending: PendingNav) void {
    const client = serverClient(rt, pending.lang) orelse return;
    client.session.cancelCodeActions(pending.id);
}

/// Frees the actions the last answer kept and forgets them.
fn freeCodeActionList(rt: *Runtime) void {
    if (rt.lsp.code_actions_ready) |*list| {
        list.reply.deinit(rt.gpa);
        rt.gpa.free(list.items);
    }
    rt.lsp.code_actions_ready = null;
}

/// Tells the server the buffer's whole text as it is now, as the document's next version. The caller has found that the text
/// differs from what the server heard; this clears the debounce. False, and nothing sent, when the text is not valid UTF-8: JSON
/// cannot carry it (`d.invalid` says so until a later text is valid).
fn sendText(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!bool {
    const text = try ed.text().toOwned(rt.gpa);
    defer rt.gpa.free(text);
    if (!std.unicode.utf8ValidateSlice(text)) {
        d.invalid = true;
        return false;
    }
    d.invalid = false;
    d.version += 1;
    d.sent_seq = ed.changeSeq();
    d.dirty_since = null;
    try client.session.didChange(d.uri, d.version, text);
    return true;
}

/// Keeps the language servers in step with the buffers: starts a server for a language the first time a file of it is open,
/// tells it about each buffer (opened, changed after the text has been quiet a moment, saved, closed), listens to it, and turns
/// what it says about a document (its diagnostics) into decorations.
pub fn serviceLsp(rt: *Runtime) Runtime.Error!void {
    if (!rt.lsp.enabled) return;
    // documents whose buffer is gone, is no longer a file of that language, or whose path changed (`save_as`, or a `set_root` that
    // moves it: the uri cannot follow), are closed; the loop below opens a new one when the buffer still wants a server
    var k = rt.lsp.docs.items.len;
    while (k > 0) {
        k -= 1;
        const d = &rt.lsp.docs.items[k];
        const keep = if (rt.ws.bufferOf(d.id)) |ed| blk: {
            const path = rt.ws.pathOf(d.id) orelse break :blk false;
            break :blk runtime_syntax.langOf(path, ed) == d.lang and std.mem.eql(u8, path, d.path);
        } else false;
        if (keep) continue;
        if (d.opened) {
            if (serverClient(rt, d.lang)) |c| c.session.didClose(d.uri) catch {};
        }
        if (rt.ws.bufferOf(d.id)) |ed| ed.setDecorations(.diagnostics, &.{}) catch {};
        const gone = d.id;
        // An answer for this document will not come: a request that waited for it is cancelled, and a save that waited for the
        // request is made plainly (when the buffer is still there).
        if (rt.lsp.format) |pending| {
            if (pending.doc == gone) {
                cancelFormatRequest(rt, pending);
                rt.lsp.format = null;
            }
        }
        if (rt.lsp.code_actions) |pending| {
            if (pending.doc == gone) {
                cancelCodeActionsRequest(rt, pending);
                rt.lsp.code_actions = null;
            }
        }
        if (rt.lsp.code_actions_ready) |list| {
            if (list.doc == gone) freeCodeActionList(rt);
        }
        freeDoc(rt.gpa, d);
        _ = rt.lsp.docs.orderedRemove(k);
        if (rt.lsp.save_after_format == gone) try saveWithoutFormat(rt, gone);
    }
    // a buffer with a language that has a server gets a document
    var i: usize = 0;
    while (i < rt.ws.count()) : (i += 1) {
        const id = rt.ws.idAt(i);
        const path = rt.ws.pathAtIndex(i) orelse continue;
        const ed = rt.ws.bufferOf(id) orelse continue;
        const lang = runtime_syntax.langOf(path, ed) orelse continue;
        if (rt.lsp.commands.get(lang) == null) continue;
        if (docOf(rt, id) != null) continue;
        const uri = lsp.proto.pathToUri(rt.gpa, path) catch return error.OutOfMemory;
        errdefer rt.gpa.free(uri);
        const doc_path = try rt.gpa.dupe(u8, path);
        errdefer rt.gpa.free(doc_path);
        try rt.lsp.docs.append(rt.gpa, .{ .id = id, .lang = lang, .path = doc_path, .uri = uri });
    }
    // each server is started when a document needs it, listened to, and its documents brought up to date. Listening comes
    // first: a server that has gone is freed below, with what it said, in the same round that notices it (the health check
    // that sees `failed` must already be able to say why).
    for (rt.lsp.servers.items) |sv| if (sv.client) |c| c.update();
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    for (rt.lsp.docs.items) |*d| {
        const client = (try serverFor(rt, d.lang)) orelse continue;
        if (client.session.state == .dead) {
            // the server went away: it is not started again, and what it said is no longer true. What it wrote on its standard
            // error before it went is why: keep its first line with the server, for the health check, then free the client.
            const was_ready = client.session.was_ready;
            const said = try saidLine(rt.gpa, client.standardError());
            client.deinit();
            for (rt.lsp.servers.items) |*sv| {
                if (sv.lang == d.lang) {
                    sv.was_ready = sv.was_ready or was_ready;
                    sv.client = null;
                    rt.gpa.free(sv.said);
                    sv.said = said;
                }
            }
            for (rt.lsp.docs.items) |*o| {
                if (o.lang == d.lang) {
                    o.opened = false;
                    if (rt.ws.bufferOf(o.id)) |ed| ed.setDecorations(.diagnostics, &.{}) catch {};
                }
            }
            // An answer will not come: the formatting request for this language is forgotten, and a save that waited for it is
            // made now, unformatted.
            if (rt.lsp.format) |pending| {
                if (pending.lang == d.lang) rt.lsp.format = null;
            }
            if (rt.lsp.code_actions) |pending| {
                if (pending.lang == d.lang) rt.lsp.code_actions = null; // the client is gone: the session with it
            }
            if (rt.lsp.save_after_format) |waiting| {
                if (docOf(rt, waiting)) |o| {
                    if (o.lang == d.lang) try saveWithoutFormat(rt, waiting);
                }
            }
            continue;
        }
    }
    for (rt.lsp.servers.items) |sv| if (sv.client) |c| c.update();
    for (rt.lsp.docs.items) |*d| {
        const client = serverClient(rt, d.lang) orelse continue;
        if (client.session.state != .ready) continue;
        const ed = rt.ws.bufferOf(d.id) orelse continue;
        const seq = ed.changeSeq();
        if (!d.opened) {
            const text = try ed.text().toOwned(rt.gpa);
            defer rt.gpa.free(text);
            if (!std.unicode.utf8ValidateSlice(text)) {
                d.invalid = true;
                continue;
            }
            d.invalid = false;
            d.version = 1;
            d.sent_seq = seq;
            d.opened = true;
            try client.session.didOpen(d.uri, languageId(d.lang), d.version, text);
        } else if (seq != d.sent_seq) {
            const since = d.dirty_since orelse blk: {
                d.dirty_since = now;
                break :blk now;
            };
            if (now - since >= lsp_quiet_ns) {
                _ = try sendText(rt, d, ed, client);
            }
        }
        try takeCompletionReply(rt, d, ed, client);
        try takeNavigationReplies(rt, d, ed, client);
        try takeFormatReply(rt, d, ed, client);
        try takeReferencesReply(rt, d, ed, client);
        try takeImplementationsReply(rt, d, ed, client);
        try takeSymbolsReply(rt, d, ed, client);
        try takeWorkspaceSymbolsReply(rt, d, ed, client);
        try takeRenameReply(rt, d, ed, client);
        try takeCodeActionsReply(rt, d, ed, client);
        if (client.session.takePublished(d.uri)) |taken| {
            var p = taken;
            defer p.deinit(rt.gpa);
            // what the server says is about the text it heard; it is placed only if that is still the text
            const fresh = (p.version == null or p.version.? == d.version) and ed.changeSeq() == d.sent_seq;
            if (fresh) try placeDiagnostics(rt, d, ed, client.session.encoding, p);
        }
    }
    // what was queued goes out now, not at the next call
    for (rt.lsp.servers.items) |sv| if (sv.client) |c| c.update();
}

/// Whether `.complete` would do something: language servers are on, the current buffer has a document the server has been told
/// about, and the server has finished starting.
pub fn completionReady(rt: *const Runtime) bool {
    if (!rt.lsp.enabled) return false;
    const id = rt.ws.currentId();
    const doc = for (rt.lsp.docs.items) |*d| {
        if (d.id == id) break d;
    } else return false;
    if (!doc.opened or doc.invalid) return false;
    const client = serverClient(rt, doc.lang) orelse return false;
    return client.session.state == .ready;
}

/// Whether `.format_selection` would do something: `completionReady`, and the current buffer has a selection that selects something.
pub fn formatSelectionReady(rt: *const Runtime) bool {
    if (!completionReady(rt)) return false;
    const ed = rt.ws.bufferOf(rt.ws.currentId()) orelse return false;
    return firstSelection(ed) != null;
}

/// `.complete`: asks the server for completions at the primary caret of the current buffer. Nothing when `completionReady` is
/// false or the buffer has more than one caret. The server must have the text as it is now: when the buffer has changed since
/// the server was last told (the debounce has not run out), it is told at once, before the request. The word being completed
/// is the run of word bytes (`completion.isWordByte`) before the caret on its line; its start is the anchor. The position goes
/// in the encoding the session negotiated (`lsp.proto.utf16Col` for UTF-16). A newer request replaces one in flight.
/// `trigger` is the character that was just typed when that is what asks (`.`), else null.
pub fn requestCompletion(rt: *Runtime, trigger: ?u8) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    // the server must have the text the caret and the word are in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const line = text.lineOf(caret);
    const line_start = text.lineStart(line);
    var anchor = caret;
    while (anchor > line_start and completion.isWordByte(text.byteAt(anchor - 1))) anchor -= 1;

    // the column counts what the session negotiated (UTF-16 is the protocol's default)
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestCompletion(doc.uri, at.line, at.col, trigger);
    if (rt.lsp.completion) |old| cancelCompletionRequest(rt, old); // a newer request replaces it
    rt.lsp.completion = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .anchor = anchor,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// Called for each document in the server loop: when the answer to the request in flight is in (`client.session.takeCompletion`),
/// turns it into offers and gives it to the buffer (`ed.offerCompletion`). The answer is dropped, and nothing opened, when it is for
/// another document, when the text has been edited before the anchor since it was asked (`ed.changesSince(pending.seq)`: null, or
/// a change that starts before the anchor), or when the request is more than 5 seconds old. Positions of an item's `textEdit` range
/// are converted with `lspOffset`, in the session's encoding. The offers are borrowed, so they live until `offerCompletion` returns.
fn takeCompletionReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    const pending = rt.lsp.completion orelse return;
    if (pending.doc != d.id) return;
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `complete` can ask again
        cancelCompletionRequest(rt, pending);
        rt.lsp.completion = null;
        return;
    }
    var c = client.session.takeCompletion(pending.id) orelse return;
    defer c.deinit(rt.gpa);
    rt.lsp.completion = null;

    // an edit before the word means the answer is about text that is no longer there; typing after it is fine (the buffer
    // narrows the list by itself)
    const changes = ed.changesSince(pending.seq) orelse return;
    for (changes) |change| {
        if (change.start < pending.anchor) return;
    }

    const offers = try rt.gpa.alloc(core.CompletionOffer, c.items.len);
    defer rt.gpa.free(offers);
    const text = ed.text();
    for (c.items, offers) |it, *o| {
        o.* = .{
            .label = it.label,
            .kind = it.kind,
            .detail = it.detail,
            .filter_text = it.filter_text,
            .new_text = it.new_text,
        };
        if (it.has_range) {
            o.has_range = true;
            o.start = lspOffset(text, client.session.encoding, it.start_line, it.start_col);
            o.end = lspOffset(text, client.session.encoding, it.end_line, it.end_col);
        }
    }
    try ed.offerCompletion(pending.anchor, c.is_incomplete, offers);
    rt.redraw = true;
}

/// Shows what a server said about a document: each diagnostic as a decoration over its range, carrying the index of its text.
fn placeDiagnostics(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, encoding: lsp.Encoding, p: lsp.Published) Runtime.Error!void {
    const decos = try rt.gpa.alloc(core.Decoration, p.diagnostics.len);
    defer rt.gpa.free(decos);
    const messages = try rt.gpa.alloc([]u8, p.diagnostics.len);
    var made: usize = 0;
    errdefer {
        for (messages[0..made]) |m| rt.gpa.free(m);
        rt.gpa.free(messages);
    }
    const text = ed.text();
    for (p.diagnostics, decos, messages, 0..) |dg, *deco, *msg, n| {
        msg.* = try rt.gpa.dupe(u8, dg.message);
        made += 1;
        var start = lspOffset(text, encoding, dg.start_line, dg.start_col);
        var end = lspOffset(text, encoding, dg.end_line, dg.end_col);
        if (end <= start) { // a point: one character, so there is something to mark
            end = text.next(start);
            if (end == start and start > 0) start = text.prev(start);
        }
        deco.* = .{
            .start = start,
            .end = end,
            .kind = switch (dg.severity) {
                1 => .diagnostic_error,
                2 => .diagnostic_warning,
                3 => .diagnostic_info,
                else => .diagnostic_hint,
            },
            .id = @intCast(n),
        };
    }
    try ed.setDecorations(.diagnostics, decos);
    for (d.messages) |m| rt.gpa.free(m);
    rt.gpa.free(d.messages);
    d.messages = messages;
    rt.redraw = true;
}

/// Where a position the server gave (a line and a column in the encoding it uses) is, as a byte offset into the text.
fn lspOffset(text: anytype, encoding: lsp.Encoding, line: usize, col: usize) usize {
    if (line >= text.lineCount()) return text.len();
    const start = text.lineStart(line);
    const l = text.line(line);
    const within = switch (encoding) {
        .utf8 => @min(col, l.len),
        .utf16 => lsp.proto.byteOff(l, col),
    };
    return start + within;
}

/// The LSP position of the byte offset `at` in `text`: its line and its column in the session's encoding. This is how a caret goes to
/// hover, definition, completion, references and rename, and how a selection's ends go to range formatting; the offset is clamped to
/// the text.
const Position = struct { line: usize, col: usize };

fn positionOf(text: anytype, encoding: lsp.Encoding, at: usize) Position {
    const off = @min(at, text.len());
    const line = text.lineOf(off);
    const line_start = text.lineStart(line);
    const col = switch (encoding) {
        .utf8 => off - line_start,
        .utf16 => lsp.proto.utf16Col(text.line(line), off - line_start),
    };
    return .{ .line = line, .col = col };
}

/// Forgets the hover text (the user dismissed the box): asking again shows it again.
pub fn clearHover(rt: *Runtime) void {
    rt.gpa.free(rt.lsp.hover_text);
    rt.lsp.hover_text = &.{};
    rt.lsp.hover_doc = null;
}

/// The hover text to show now, forgetting it for good when it no longer applies: `lsp.hover_text` while the current buffer is the one it was said for, its caret and its text are as they were
/// (`changeSeq` and the primary caret unchanged), and "" otherwise.
pub fn hoverShown(rt: *Runtime) []const u8 {
    const id = rt.lsp.hover_doc orelse return "";
    const here = id == rt.ws.currentId() and blk: {
        const ed = rt.ws.current();
        break :blk ed.sels.items[ed.primary].head == rt.lsp.hover_caret and ed.changeSeq() == rt.lsp.hover_seq;
    };
    if (here) return rt.lsp.hover_text;
    // The caret moved, the text changed or another buffer became current: this hover was asked for somewhere that is no longer where the
    // user is, so it is forgotten. Keeping it would show it again whenever the caret came back, without the user asking.
    clearHover(rt);
    return "";
}

/// `.hover`: asks the server what it says about the primary caret of the current buffer (like `requestCompletion`: nothing when
/// `completionReady` is false or there is more than one caret; the server is told the text as it is now first; the position goes in the
/// session's encoding). Records the request in `lsp.hover` with the buffer's `changeSeq` and caret.
pub fn requestHover(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestHover(doc.uri, at.line, at.col);
    if (rt.lsp.hover) |old| cancelNavRequest(rt, old, .hover); // a newer request replaces it
    rt.lsp.hover = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// `.definition`: the same with `Session.requestDefinition`, recorded in `lsp.definition`.
pub fn requestDefinition(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestDefinition(doc.uri, at.line, at.col);
    if (rt.lsp.definition) |old| cancelNavRequest(rt, old, .definition); // a newer request replaces it
    rt.lsp.definition = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// Called for each document in the server loop, after `takeCompletionReply`. When the answer to the hover request in flight is in
/// (`client.session.takeHover`) and the request is for this document: unless the text or the caret changed since it was asked, or it is
/// more than 5 seconds old, the text (`Hover.text`) becomes `lsp.hover_text` (with the document, caret and `changeSeq` it was asked at) and
/// `redraw` is set; an empty text sets the note "nothing to say here". The same for the definition request (and a type definition, which
/// shares its slot and handling): the first `Place` is opened (`uriToPath`, then `openFile`; the column is converted from the session's
/// encoding with `lspOffset`), the caret goes there (the view follows), and where it came from (current buffer, caret offset) is pushed on
/// `lsp.jumps` first; no places sets the note "no definition found" ("no type definition found" for a type definition); a file that cannot
/// be opened sets "cannot open <path>". Without either request in flight it does nothing.
fn takeNavigationReplies(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    if (rt.lsp.hover == null and rt.lsp.definition == null) return;
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;

    if (rt.lsp.hover) |pending| {
        if (pending.doc == d.id) {
            if (now - pending.asked > 5 * std.time.ns_per_s) {
                // never answered: give up, so `hover` can ask again
                cancelNavRequest(rt, pending, .hover);
                rt.lsp.hover = null;
            } else if (client.session.takeHover(pending.id)) |taken| {
                var h = taken;
                defer h.deinit(rt.gpa);
                rt.lsp.hover = null;
                const caret = ed.sels.items[ed.primary].head;
                // an answer about text or a caret that are no longer there is dropped, and nothing said
                if (ed.changeSeq() == pending.seq and caret == pending.caret) {
                    if (h.text.len == 0) {
                        try rt.setNote("nothing to say here", .{});
                    } else {
                        const copy = try rt.gpa.dupe(u8, h.text);
                        rt.gpa.free(rt.lsp.hover_text);
                        rt.lsp.hover_text = copy;
                        rt.lsp.hover_doc = d.id;
                        rt.lsp.hover_caret = pending.caret;
                        rt.lsp.hover_seq = pending.seq;
                        rt.redraw = true;
                    }
                }
            }
        }
    }

    const pending = rt.lsp.definition orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    if (now - pending.asked > 5 * std.time.ns_per_s) {
        cancelNavRequest(rt, pending, .definition);
        rt.lsp.definition = null;
        return;
    }
    var def = client.session.takeDefinition(pending.id) orelse return;
    defer def.deinit(rt.gpa);
    rt.lsp.definition = null;

    const caret = ed.sels.items[ed.primary].head;
    if (ed.changeSeq() != pending.seq or caret != pending.caret) return; // dropped, and nothing said
    if (def.places.len == 0) {
        if (pending.type_definition) return rt.setNote("no type definition found", .{});
        return rt.setNote("no definition found", .{});
    }
    const place = def.places[0];
    const path = (try lsp.proto.uriToPath(rt.gpa, place.uri)) orelse
        return rt.setNote("cannot open {s}", .{place.uri});
    defer rt.gpa.free(path);
    const id = (try rt.openFile(path)) orelse return rt.setNote("cannot open {s}", .{path});
    const target = rt.ws.bufferOf(id) orelse return;
    const offset = lspOffset(target.text(), client.session.encoding, place.line, place.col);
    try rt.lsp.jumps.append(rt.gpa, .{ .buffer = pending.doc, .offset = pending.caret });
    try rt.ws.run(.{ .move = .{ .to = offset } });
    rt.redraw = true;
}

/// Called for each document in the server loop, after `takeNavigationReplies`. When the answer to the formatting request in flight
/// (`.format` or `.format_selection`: one slot) is in (`client.session.takeEdits`) and the request is for this document: a request more
/// than 5 seconds old is dropped; an error sets the note "formatting failed: <message>"; an answer for a text that has changed since it
/// was asked sets "text changed while formatting: not formatted" and nothing is applied; no edits sets "already formatted"; otherwise
/// each edit's positions are converted with `lspOffset` (the session's encoding), the edits are sorted by start and one that overlaps the
/// previous is skipped, and all the rest are applied in one transaction (one undo step, carets kept in the text).
/// A save that waited for this answer (`lsp.save_after_format`) is made after the usual handling: the buffer is written as it is
/// then (formatted, or as it was for a server error or "already formatted"), so the note stays. A text that changed while the
/// request was out is not saved ("text changed while formatting: not saved"), and a request more than 5 seconds old is saved
/// unformatted ("formatting took too long: saved without it"): a dead server never makes a save do nothing.
fn takeFormatReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    const pending = rt.lsp.format orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const saving = rt.lsp.save_after_format == pending.doc;
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `format` can ask again
        cancelFormatRequest(rt, pending);
        rt.lsp.format = null;
        if (saving) {
            try rt.setNote("formatting took too long: saved without it", .{});
            try saveWithoutFormat(rt, pending.doc);
        }
        return;
    }
    var r = client.session.takeEdits(pending.id) orelse return;
    defer r.deinit(rt.gpa);
    rt.lsp.format = null;

    if (ed.changeSeq() != pending.seq) {
        if (!saving) return rt.setNote("text changed while formatting: not formatted", .{});
        rt.lsp.save_after_format = null;
        return rt.setNote("text changed while formatting: not saved", .{});
    }
    if (r.message.len > 0) {
        try rt.setNote("formatting failed: {s}", .{r.message});
        if (saving) try saveWithoutFormat(rt, pending.doc);
        return;
    }
    if (r.files.len == 0 or r.files[0].edits.len == 0) {
        try rt.setNote("already formatted", .{});
        if (saving) try saveWithoutFormat(rt, pending.doc);
        return;
    }

    const text = ed.text();
    const reply_edits = r.files[0].edits;
    const edits = try rt.gpa.alloc(core.Edit, reply_edits.len);
    defer rt.gpa.free(edits);
    for (reply_edits, edits) |e, *o| {
        const a = lspOffset(text, client.session.encoding, e.start_line, e.start_col);
        const b = lspOffset(text, client.session.encoding, e.end_line, e.end_col);
        o.* = .{ .start = @min(a, b), .end = @max(a, b), .text = e.new_text };
    }
    // in order, so an edit that overlaps the one before it can be dropped
    std.sort.insertion(core.Edit, edits, {}, struct {
        fn lessThan(_: void, a: core.Edit, b: core.Edit) bool {
            return a.start < b.start;
        }
    }.lessThan);
    var keep: usize = 0;
    for (edits) |e| {
        if (keep > 0 and e.start < edits[keep - 1].end) continue; // overlaps the previous edit
        edits[keep] = e;
        keep += 1;
    }
    if (keep == 0) {
        try rt.setNote("already formatted", .{});
        if (saving) try saveWithoutFormat(rt, pending.doc);
        return;
    }
    try ed.transact(edits[0..keep], .keep);
    rt.redraw = true;
    if (saving) try saveWithoutFormat(rt, pending.doc);
}

/// `.definition_back`: pops `lsp.jumps` until one whose buffer is still open, switches to it and puts the caret at the offset (clamped to the
/// text). Nothing when there is none.
pub fn jumpBack(rt: *Runtime) Runtime.Error!void {
    while (rt.lsp.jumps.pop()) |j| {
        _ = rt.ws.bufferOf(j.buffer) orelse continue; // closed since: nothing to go back to there
        try rt.ws.run(.{ .buffer = .{ .switch_to = j.buffer } });
        const ed = rt.ws.bufferOf(j.buffer) orelse continue;
        try rt.ws.run(.{ .move = .{ .to = @min(j.offset, ed.text().len()) } });
        rt.redraw = true;
        return;
    }
}

/// `.auto_complete`: flips `lsp.auto_complete` and sets the note "completion as you type: on" or "... off".
pub fn toggleAutoComplete(rt: *Runtime) Runtime.Error!void {
    rt.lsp.auto_complete = !rt.lsp.auto_complete;
    if (rt.lsp.auto_complete) {
        try rt.setNote("completion as you type: on", .{});
    } else {
        try rt.setNote("completion as you type: off", .{});
    }
}

/// After a command, with `lsp.auto_complete` on: when the command was `.insert` of text whose last byte is `.` or a word byte
/// (`completion.isWordByte`) and the buffer has one caret, asks for completions (as `requestCompletion`, silently when `completionReady` is
/// false) when the byte is `.` (the trigger character, `triggerKind` 2), or when it ends a word of at least two bytes and the buffer's
/// completion list is not open already (an open list narrows by itself). Does nothing when `lsp.auto_complete` is off.
pub fn autoCompleteAfter(rt: *Runtime, cmd: core.Command) Runtime.Error!void {
    if (!rt.lsp.auto_complete) return;
    const typed = switch (cmd) {
        .insert => |t| t,
        else => return,
    };
    if (typed.len == 0) return;
    const last = typed[typed.len - 1];
    if (last == '.') return requestCompletion(rt, '.'); // the trigger character, even after other text
    // a word byte only counts when it was typed: one byte, not a paste
    if (typed.len != 1 or !completion.isWordByte(last)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const line_start = text.lineStart(text.lineOf(caret));
    var start = caret;
    while (start > line_start and completion.isWordByte(text.byteAt(start - 1))) start -= 1;
    if (caret - start < 2) return;
    if (ed.completionOpen()) return; // it narrows by itself
    try requestCompletion(rt, null);
}

/// `.format`: asks the document's server to format it (`Session.requestFormatting`, with the buffer's tab width and spaces), recorded in `lsp.format`; the answer is
/// applied by the server loop (see `takeFormatReply`).
pub fn requestFormat(rt: *Runtime) Runtime.Error!void {
    _ = try requestFormatFor(rt, rt.ws.currentId(), .document);
}

/// `.format_selection`: the same for the text of the first selection of the current buffer that selects something (a plain caret is
/// skipped): the range's start and end as LSP positions in the session's encoding, as hover and rename convert a caret, with a backwards
/// selection normalised. Nothing when `formatSelectionReady` is false. The answer is applied exactly as `.format`'s (`takeFormatReply`); a
/// save never waits for it (`lsp.save_after_format` is not involved: a save-time format is always the whole document).
pub fn requestFormatSelection(rt: *Runtime) Runtime.Error!void {
    const id = rt.ws.currentId();
    const ed = rt.ws.bufferOf(id) orelse return;
    const sel = firstSelection(ed) orelse return;
    _ = try requestFormatFor(rt, id, .{ .range = .{ .start = sel.start(), .end = sel.end() } });
}

/// The first selection of `ed` that selects something (its ends differ), or null when every selection is a plain caret.
fn firstSelection(ed: *const core.Buffer) ?core.Selection {
    for (ed.sels.items) |s| {
        if (!s.isEmpty()) return s;
    }
    return null;
}

/// What a formatting request asks for: the whole document, or a byte range in it (a selection).
const FormatScope = union(enum) {
    document,
    range: struct { start: usize, end: usize },
};

/// Asks the server of the document `id` to format it (or the byte range in `scope`), recording the request in `lsp.format`. False, with
/// nothing asked, when there is no document, the server has not been told about it, or the server is not ready (the test `.format` uses).
/// A save that waited for another buffer's formatting is made before its request is replaced, so no save is lost; a range request is not
/// the whole-document format a save waits for, so a save that waited for this buffer's is made now too, unformatted.
fn requestFormatFor(rt: *Runtime, id: core.BufferId, scope: FormatScope) Runtime.Error!bool {
    if (!rt.lsp.enabled) return false;
    const doc = docOf(rt, id) orelse return false;
    if (!doc.opened or doc.invalid) return false;
    const client = serverClient(rt, doc.lang) orelse return false;
    if (client.session.state != .ready) return false;
    const ed = rt.ws.bufferOf(id) orelse return false;
    const whole_document = switch (scope) {
        .document => true,
        .range => false,
    };
    if (rt.lsp.save_after_format) |waiting| {
        if (!whole_document or waiting != id) try saveWithoutFormat(rt, waiting);
    }

    // the server must format the text as it is now: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return false;

    const fid = switch (scope) {
        .document => try client.session.requestFormatting(doc.uri, ed.tab_width, true),
        .range => |r| blk: {
            const text = ed.text();
            const start = positionOf(text, client.session.encoding, r.start);
            const end = positionOf(text, client.session.encoding, r.end);
            break :blk try client.session.requestRangeFormatting(doc.uri, start.line, start.col, end.line, end.col, ed.tab_width, true);
        },
    };
    if (rt.lsp.format) |old| cancelFormatRequest(rt, old); // a newer request replaces it
    rt.lsp.format = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = fid,
        .seq = seq,
        .caret = 0,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
    return true;
}

/// `file.save` with `settings.format_on_save`: when the current buffer has a file and its server is ready (the test `.format` uses),
/// asks for the formatting and remembers that this buffer's save waits for the answer (`lsp.save_after_format`). The write itself
/// is made by the server loop when the answer is in (`takeFormatReply`), or when it can no longer come. False, with the save still
/// to be made plainly, when the formatting cannot be asked for.
pub fn formatThenSave(rt: *Runtime) Runtime.Error!bool {
    const id = rt.ws.currentId();
    if (rt.lsp.save_after_format == id) return false; // a save for this buffer already waits
    if (rt.ws.pathOf(id) == null) return false;
    if (!completionReady(rt)) return false;
    if (rt.lsp.save_after_format) |waiting| try saveWithoutFormat(rt, waiting); // its request is about to be replaced
    rt.lsp.save_after_format = id;
    errdefer rt.lsp.save_after_format = null;
    if (!(try requestFormatFor(rt, id, .document))) {
        rt.lsp.save_after_format = null;
        return false;
    }
    return true;
}

/// Makes a save that waited for the formatting of `id` now, without the formatting: the answer cannot come, or another request
/// replaces it. A save the user asked for is made however the server behaves. A buffer that is gone has no text to write.
fn saveWithoutFormat(rt: *Runtime, id: core.BufferId) Runtime.Error!void {
    if (rt.lsp.save_after_format == id) rt.lsp.save_after_format = null;
    if (rt.ws.bufferOf(id) == null) return;
    try rt.saveBuffer(id, false);
}

/// `.references`: asks the document's server (`Session.requestReferences`, at the caret), recorded in `lsp.references`; the server loop turns the
/// answer into `lsp.references_ready` (see `takeReferencesReply`). A newer request replaces one in flight, and a list that came and was not read is
/// freed.
pub fn requestReferences(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    // the server must have the text the caret is in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestReferences(doc.uri, at.line, at.col);
    if (rt.lsp.references) |old| cancelNavRequest(rt, old, .references); // a newer request replaces it
    if (rt.lsp.references_ready) |old| { // a list nobody read goes: this request's answer replaces it
        runtime_search.freeHits(rt.gpa, old);
        rt.lsp.references_ready = null;
    }
    rt.lsp.references = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// The line `n` of `bytes` without its line ending, and its 0-based number: the last line when `n` is past the end.
const LineInBytes = struct { line: usize, text: []const u8 };

fn lineInBytes(bytes: []const u8, n: usize) LineInBytes {
    var line: usize = 0;
    var start: usize = 0;
    while (line < n) {
        const nl = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse break;
        start = nl + 1;
        line += 1;
    }
    var end = std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse bytes.len;
    if (end > start and bytes[end - 1] == '\r') end -= 1;
    return .{ .line = line, .text = bytes[start..end] };
}

/// The path to show for a hit: relative to the root (with `/`) when it is under it, as search in files shows its hits, else absolute; owned.
fn displayPath(rt: *const Runtime, abs: []const u8) Runtime.Error![]u8 {
    const under = abs.len > rt.root.len and std.mem.startsWith(u8, abs, rt.root) and std.fs.path.isSep(abs[rt.root.len]);
    if (!under) return rt.gpa.dupe(u8, abs);
    const rel = try rt.gpa.dupe(u8, abs[rt.root.len + 1 ..]);
    if (builtin.os.tag == .windows) std.mem.replaceScalar(u8, rel, '\\', '/');
    return rel;
}

/// One place as a search hit: the path (see `displayPath`), the 0-based line, the 0-based codepoint column, and the line's text trimmed as in
/// search in files; everything owned. The position is clamped to the file. Null when the place names no file (not a `file://` URI), a file that
/// cannot be read or is not text, or a file that is not open and cannot be read. The text comes from the open buffer when there is one, else from
/// disk, with the limits of search in files (`runtime_search.readProjectFile`).
fn referenceHit(rt: *Runtime, encoding: lsp.Encoding, place: lsp.Place) Runtime.Error!?runtime_search.Hit {
    const path = (try lsp.proto.uriToPath(rt.gpa, place.uri)) orelse return null;
    defer rt.gpa.free(path);
    const abs = try rt.resolve(path);
    defer rt.gpa.free(abs);

    const shown = try displayPath(rt, abs);
    errdefer rt.gpa.free(shown);

    var line: usize = 0;
    var col: usize = 0;
    var text: []u8 = undefined;
    if (rt.ws.findByPath(abs)) |id| {
        const ed = rt.ws.bufferOf(id) orelse {
            rt.gpa.free(shown); // not possible: findByPath found the buffer
            return null;
        };
        const body = ed.text();
        line = @min(place.line, body.lineCount() - 1);
        const start = body.lineStart(line);
        var l = body.line(line);
        if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1]; // the line ending is not part of the line
        const off = lspOffset(body, encoding, line, place.col);
        const within = if (off > start) @min(off - start, l.len) else 0;
        col = std.unicode.utf8CountCodepoints(l[0..within]) catch within;
        text = try runtime_search.hitText(rt.gpa, l);
    } else {
        const bytes = (try runtime_search.readProjectFile(rt, abs)) orelse {
            rt.gpa.free(shown);
            return null;
        };
        defer rt.gpa.free(bytes);
        const found = lineInBytes(bytes, place.line);
        line = found.line;
        const within = switch (encoding) {
            .utf8 => @min(place.col, found.text.len),
            .utf16 => lsp.proto.byteOff(found.text, place.col),
        };
        col = std.unicode.utf8CountCodepoints(found.text[0..within]) catch within;
        text = try runtime_search.hitText(rt.gpa, found.text);
    }
    return .{ .path = shown, .line = line, .col = col, .text = text };
}

/// Called for each document in the server loop, after `takeFormatReply`. When the answer to the references request in flight is in
/// (`client.session.takeDefinition`) and the request is for this document, the places are turned into hits (`takePlacesReply`).
fn takeReferencesReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    return takePlacesReply(rt, d, ed, client, &rt.lsp.references, &rt.lsp.references_ready, .references, "no references found");
}

/// The same for the implementations request (`textDocument/implementation`), whose places are the same shape (`no implementations found`).
fn takeImplementationsReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    return takePlacesReply(rt, d, ed, client, &rt.lsp.implementations, &rt.lsp.implementations_ready, .implementations, "no implementations found");
}

/// Called for each document in the server loop, after `takeFormatReply`. When the answer to the place request in `pending_slot`
/// (`client.session.takeDefinition`: a definition, type definition, references or implementation) is in and the request is for this
/// document: one more than 5 seconds old is dropped; an answer for a text that has changed since it was asked is dropped silently;
/// no places sets the note `note`; otherwise each place becomes a search hit (`referenceHit`), at most `hits_max` of them
/// (`truncated` says the rest are not listed), stored in `ready_slot`, which the matching `take...` hands out once. A list that came
/// and was not read is freed here when a newer one replaces it, and at `deinit`.
fn takePlacesReply(
    rt: *Runtime,
    d: *LspDoc,
    ed: *core.Buffer,
    client: *lsp.Client,
    pending_slot: *?PendingNav,
    ready_slot: *?core.SearchHits,
    comptime cancel_kind: NavKind,
    comptime note: []const u8,
) Runtime.Error!void {
    const pending = pending_slot.* orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so the command can ask again
        cancelNavRequest(rt, pending, cancel_kind);
        pending_slot.* = null;
        return;
    }
    var answer = client.session.takeDefinition(pending.id) orelse return;
    defer answer.deinit(rt.gpa);
    pending_slot.* = null;

    if (ed.changeSeq() != pending.seq) return; // dropped, and nothing said
    if (answer.places.len == 0) return rt.setNote(note, .{});

    var hits: std.ArrayList(runtime_search.Hit) = .empty;
    errdefer {
        for (hits.items) |h| {
            rt.gpa.free(h.path);
            rt.gpa.free(h.text);
        }
        hits.deinit(rt.gpa);
    }
    var truncated = false;
    for (answer.places) |place| {
        const hit = (try referenceHit(rt, client.session.encoding, place)) orelse continue;
        if (hits.items.len >= runtime_search.hits_max) {
            truncated = true;
            rt.gpa.free(hit.path);
            rt.gpa.free(hit.text);
            break;
        }
        errdefer {
            rt.gpa.free(hit.path);
            rt.gpa.free(hit.text);
        }
        try hits.append(rt.gpa, hit);
    }

    const items = try hits.toOwnedSlice(rt.gpa);
    if (ready_slot.*) |old| runtime_search.freeHits(rt.gpa, old);
    ready_slot.* = .{ .items = items, .truncated = truncated };
    rt.redraw = true;
}

/// The word a symbol kind is listed with: the protocol's `SymbolKind` number as a short name, else `symbol`.
fn symbolKindWord(kind: u8) []const u8 {
    return switch (kind) {
        5 => "class",
        6 => "method",
        8 => "field",
        10 => "enum",
        11 => "interface",
        12 => "fn",
        13 => "var",
        14 => "const",
        22 => "member",
        23 => "struct",
        else => "symbol",
    };
}

/// Called for each document in the server loop, after `takeReferencesReply`. When the answer to the symbols request in flight is in
/// (`client.session.takeSymbols`) and the request is for this document: one more than 5 seconds old is dropped; an answer for a text
/// that has changed since it was asked is dropped silently; no symbols sets the note "no symbols found"; otherwise each symbol
/// becomes a search hit in the order the answer has them (the text's order, depth first), at most `hits_max` of them (`truncated`
/// says the rest are not listed), stored in `lsp.symbols_ready`, which `takeSymbols` hands out once. The hit's path is the
/// document's as references show a place's, its line and codepoint column are where the name starts, and its text is the kind word and
/// the name (`fn main`). A list that came and was not read is freed here when a newer one replaces it, and at `deinit`.
fn takeSymbolsReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    const pending = rt.lsp.symbols orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `symbols` can ask again
        cancelNavRequest(rt, pending, .symbols);
        rt.lsp.symbols = null;
        return;
    }
    var answer = client.session.takeSymbols(pending.id) orelse return;
    defer answer.deinit(rt.gpa);
    rt.lsp.symbols = null;

    if (ed.changeSeq() != pending.seq) return; // dropped, and nothing said
    if (answer.symbols.len == 0) return rt.setNote("no symbols found", .{});

    // the path is the document's, as references show a place's
    const path = (try lsp.proto.uriToPath(rt.gpa, d.uri)) orelse return;
    defer rt.gpa.free(path);
    const abs = try rt.resolve(path);
    defer rt.gpa.free(abs);
    const shown = try displayPath(rt, abs);
    defer rt.gpa.free(shown);

    var hits: std.ArrayList(runtime_search.Hit) = .empty;
    errdefer {
        for (hits.items) |h| {
            rt.gpa.free(h.path);
            rt.gpa.free(h.text);
        }
        hits.deinit(rt.gpa);
    }
    var truncated = false;
    const body = ed.text();
    const last_line = body.lineCount() - 1;
    for (answer.symbols) |sym| {
        if (hits.items.len >= runtime_search.hits_max) {
            truncated = true;
            break;
        }
        const line = @min(sym.line, last_line);
        const start = body.lineStart(line);
        var l = body.line(line);
        if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1]; // the line ending is not part of the line
        const off = lspOffset(body, client.session.encoding, line, sym.col);
        const within = if (off > start) @min(off - start, l.len) else 0;
        const col = std.unicode.utf8CountCodepoints(l[0..within]) catch within;

        const text = try std.fmt.allocPrint(rt.gpa, "{s} {s}", .{ symbolKindWord(sym.kind), sym.name });
        errdefer rt.gpa.free(text);
        const hit_path = try rt.gpa.dupe(u8, shown);
        errdefer rt.gpa.free(hit_path);
        try hits.append(rt.gpa, .{ .path = hit_path, .line = line, .col = col, .text = text });
    }

    const items = try hits.toOwnedSlice(rt.gpa);
    if (rt.lsp.symbols_ready) |old| runtime_search.freeHits(rt.gpa, old);
    rt.lsp.symbols_ready = .{ .items = items, .truncated = truncated };
    rt.redraw = true;
}

/// `.symbols`: asks the document's server for the symbols of the current document (`Session.requestSymbols`), like `requestReferences`; the answer becomes
/// `lsp.symbols_ready` (see `takeSymbolsReply`). A newer request replaces one in flight; a list nobody read is freed. Nothing without a ready server.
pub fn requestSymbols(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const id = rt.ws.currentId();
    const doc = docOf(rt, id) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;
    const ed = rt.ws.bufferOf(id) orelse return;

    // the server must have the text the symbols are in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const asked = try client.session.requestSymbols(doc.uri);
    if (rt.lsp.symbols) |old| cancelNavRequest(rt, old, .symbols); // a newer request replaces it
    if (rt.lsp.symbols_ready) |old| { // a list nobody read goes: this request's answer replaces it
        runtime_search.freeHits(rt.gpa, old);
        rt.lsp.symbols_ready = null;
    }
    rt.lsp.symbols = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = asked,
        .seq = seq,
        .caret = 0,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// `.type_definition`: like `requestDefinition`, with `textDocument/typeDefinition`: goes to where the type of the name under the caret is defined (remembering where it came
/// from, as a definition does). The answer is handled with a definition's (`takeNavigationReplies`); none is the note "no type definition found".
pub fn requestTypeDefinition(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestTypeDefinition(doc.uri, at.line, at.col);
    if (rt.lsp.definition) |old| cancelNavRequest(rt, old, .definition); // a newer request replaces it
    rt.lsp.definition = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
        .type_definition = true,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// `.implementations`: like `requestReferences`, with `textDocument/implementation`; the answer becomes a list of places (`takeImplementations`); none is the note
/// `no implementations found`.
pub fn requestImplementations(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    // the server must have the text the caret is in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestImplementation(doc.uri, at.line, at.col);
    if (rt.lsp.implementations) |old| cancelNavRequest(rt, old, .implementations); // a newer request replaces it
    if (rt.lsp.implementations_ready) |old| { // a list nobody read goes: this request's answer replaces it
        runtime_search.freeHits(rt.gpa, old);
        rt.lsp.implementations_ready = null;
    }
    rt.lsp.implementations = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// See `Runtime.takeImplementations`.
pub fn takeImplementations(rt: *Runtime) ?core.SearchHits {
    const hits = rt.lsp.implementations_ready orelse return null;
    rt.lsp.implementations_ready = null;
    return hits;
}

/// Called for each document in the server loop, after `takeSymbolsReply`. When the answer to the workspace symbols request in flight is
/// in (`client.session.takeWorkspaceSymbols`) and the request is for this document: one more than 5 seconds old is dropped; no symbols
/// sets the note "no symbols found"; otherwise each symbol becomes a search hit in the server's order, at most `hits_max` of them
/// (`truncated` says the rest are not listed), stored in `lsp.workspace_symbols_ready`, which `takeWorkspaceSymbols` hands out once.
/// The hit's path is the symbol's own document, relative to the root as references show a place's; its line and codepoint column are
/// where the name starts (the column is converted from the session's encoding when the file is a document the server knows, and
/// taken as it is otherwise); its text is the kind word and the name (`fn main`). A list that came and was not read is freed when a
/// newer one replaces it, and at `deinit`.
fn takeWorkspaceSymbolsReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    _ = ed; // the answer is about the whole workspace, not this document's text
    const pending = rt.lsp.workspace_symbols orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `workspace_symbols` can ask again
        cancelNavRequest(rt, pending, .workspace_symbols);
        rt.lsp.workspace_symbols = null;
        return;
    }
    var answer = client.session.takeWorkspaceSymbols(pending.id) orelse return;
    defer answer.deinit(rt.gpa);
    rt.lsp.workspace_symbols = null;

    if (answer.symbols.len == 0) return rt.setNote("no symbols found", .{});

    var hits: std.ArrayList(runtime_search.Hit) = .empty;
    errdefer {
        for (hits.items) |h| {
            rt.gpa.free(h.path);
            rt.gpa.free(h.text);
        }
        hits.deinit(rt.gpa);
    }
    var truncated = false;
    for (answer.symbols) |sym| {
        if (hits.items.len >= runtime_search.hits_max) {
            truncated = true;
            break;
        }
        const path = (try lsp.proto.uriToPath(rt.gpa, sym.uri)) orelse continue;
        defer rt.gpa.free(path);
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        const shown = try displayPath(rt, abs);
        errdefer rt.gpa.free(shown);

        var line = sym.line;
        var col = sym.col;
        // The column counts the session's encoding only in a file whose text the server has; another file's position is taken as it is.
        if (rt.ws.findByPath(abs)) |id| {
            if (docOf(rt, id) != null) {
                if (rt.ws.bufferOf(id)) |target| {
                    const body = target.text();
                    const last_line = body.lineCount() - 1;
                    line = @min(line, last_line);
                    const start = body.lineStart(line);
                    var l = body.line(line);
                    if (l.len > 0 and l[l.len - 1] == '\r') l = l[0 .. l.len - 1]; // the line ending is not part of the line
                    const off = lspOffset(body, client.session.encoding, line, sym.col);
                    const within = if (off > start) @min(off - start, l.len) else 0;
                    col = std.unicode.utf8CountCodepoints(l[0..within]) catch within;
                }
            }
        }

        const text = try std.fmt.allocPrint(rt.gpa, "{s} {s}", .{ symbolKindWord(sym.kind), sym.name });
        errdefer rt.gpa.free(text);
        try hits.append(rt.gpa, .{ .path = shown, .line = line, .col = col, .text = text });
    }

    const items = try hits.toOwnedSlice(rt.gpa);
    if (rt.lsp.workspace_symbols_ready) |old| runtime_search.freeHits(rt.gpa, old);
    rt.lsp.workspace_symbols_ready = .{ .items = items, .truncated = truncated };
    rt.redraw = true;
}

/// `.workspace_symbols`: asks the server of the current document's language for `workspace/symbol` with this query (an empty query asks for nothing and does nothing); the
/// answer (`SymbolInformation[]` or `WorkspaceSymbol[]`, each with a `location` that may have no range: then line 0, column 0) becomes a list of places, one hit per symbol, in the
/// server's order, `path` taken from each symbol's own file (not the current one), `text` = kind word + space + name.
pub fn requestWorkspaceSymbols(rt: *Runtime, query: []const u8) Runtime.Error!void {
    if (query.len == 0) return;
    if (!completionReady(rt)) return;
    const id = rt.ws.currentId();
    const doc = docOf(rt, id) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;
    const ed = rt.ws.bufferOf(id) orelse return;

    // the server must have the current document's text: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const asked = try client.session.requestWorkspaceSymbols(query);
    if (rt.lsp.workspace_symbols) |old| cancelNavRequest(rt, old, .workspace_symbols); // a newer request replaces it
    if (rt.lsp.workspace_symbols_ready) |old| { // a list nobody read goes: this request's answer replaces it
        runtime_search.freeHits(rt.gpa, old);
        rt.lsp.workspace_symbols_ready = null;
    }
    rt.lsp.workspace_symbols = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = asked,
        .seq = seq,
        .caret = 0,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// See `Runtime.takeWorkspaceSymbols`.
pub fn takeWorkspaceSymbols(rt: *Runtime) ?core.SearchHits {
    const hits = rt.lsp.workspace_symbols_ready orelse return null;
    rt.lsp.workspace_symbols_ready = null;
    return hits;
}

/// See `Runtime.takeSymbols`.
pub fn takeSymbols(rt: *Runtime) ?core.SearchHits {
    const hits = rt.lsp.symbols_ready orelse return null;
    rt.lsp.symbols_ready = null;
    return hits;
}

/// See `Runtime.takeReferences`.
pub fn takeReferences(rt: *Runtime) ?core.SearchHits {
    const hits = rt.lsp.references_ready orelse return null;
    rt.lsp.references_ready = null;
    return hits;
}

/// Called for each document in the server loop, after `takeReferencesReply`. When the answer to the rename request in flight is in
/// (`client.session.takeEdits`): a request more than 5 seconds old is dropped; an error sets the note "rename failed: <message>"; an
/// answer for a text that has changed since it was asked sets "text changed while renaming: not renamed" and nothing is applied; no
/// files sets "nothing to rename". Otherwise every file's edits are applied to its buffer (the one open for that path, else opened):
/// positions are converted with `lspOffset` in the session's encoding, the edits are sorted by start with one that overlaps the
/// previous dropped, and all of them go in one transaction (one undo step per file, buffers left unsaved). A URI that is not a file
/// path, a file that cannot be opened, and an open buffer whose text changed since the server was told about it are skipped and
/// counted. The buffer that was current is made current again when the work is done, on every path. The note at the end says how
/// many places and files, whether another file was edited (so it is unsaved), and how many were skipped.
fn takeRenameReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    const pending = rt.lsp.rename orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `rename` can ask again
        cancelRenameRequest(rt, pending);
        rt.lsp.rename = null;
        return;
    }
    var r = client.session.takeEdits(pending.id) orelse return;
    defer r.deinit(rt.gpa);
    rt.lsp.rename = null;

    if (ed.changeSeq() != pending.seq) return rt.setNote("text changed while renaming: not renamed", .{});
    if (r.message.len > 0) return rt.setNote("rename failed: {s}", .{r.message});
    if (r.files.len == 0) return rt.setNote("nothing to rename", .{});

    const outcome = try applyReplyEdits(rt, pending.doc, client.session.encoding, r.files);
    rt.redraw = true;
    const plural = if (outcome.files == 1) "" else "s";
    const unsaved_text = if (outcome.unsaved) " (unsaved)" else "";
    if (outcome.skipped > 0) {
        try rt.setNote("renamed {d} places in {d} file{s}{s} ({d} skipped)", .{ outcome.places, outcome.files, plural, unsaved_text, outcome.skipped });
    } else {
        try rt.setNote("renamed {d} places in {d} file{s}{s}", .{ outcome.places, outcome.files, plural, unsaved_text });
    }
}

/// What applying an answer's edits did: the edits applied, the files they were in, whether a file other than the one asked about
/// was edited (so it is unsaved), and the files that could not be edited.
const EditOutcome = struct { places: usize, files: usize, unsaved: bool, skipped: usize };

/// Applies the edits of an answer (`files`, from an `EditReply`, a rename's or a code action's) to the buffers of their files, one
/// undo step per file, as a rename does. Every plan is built before anything changes. Each file's edits are converted to byte
/// offsets with `lspOffset` in `encoding`, sorted by start, with one that overlaps the previous dropped, and made in one
/// transaction (carets kept in the text). `doc` is the document asked about. A URI that is not a file path, a file that cannot be
/// opened, and an open buffer other than `doc` whose text changed since the server was told about it are skipped. A file that is
/// not open is opened and left unsaved. The buffer that was current is made current again when the work is done, on every path.
fn applyReplyEdits(rt: *Runtime, doc: core.BufferId, encoding: lsp.Encoding, files: []const lsp.FileEdits) Runtime.Error!EditOutcome {
    // One plan per file that can be edited, all built before anything changes. Freeing the plans frees the edit arrays, not
    // the `newText` they point into (that belongs to the answer).
    const Plan = struct { id: core.BufferId, edits: []core.Edit, count: usize };
    var plans: std.ArrayList(Plan) = .empty;
    defer {
        for (plans.items) |p| rt.gpa.free(p.edits);
        plans.deinit(rt.gpa);
    }
    var skipped: usize = 0;
    const original = rt.ws.currentId();
    defer rt.ws.run(.{ .buffer = .{ .switch_to = original } }) catch {};

    for (files) |f| {
        const path = (try lsp.proto.uriToPath(rt.gpa, f.uri)) orelse {
            skipped += 1;
            continue;
        };
        defer rt.gpa.free(path);
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);

        var found = rt.ws.findByPath(abs);
        if (found == null) {
            found = try rt.openFile(abs);
            if (found == null) {
                skipped += 1;
                continue;
            }
        }
        const id = found.?;
        const target = rt.ws.bufferOf(id) orelse {
            skipped += 1;
            continue;
        };
        // Another open buffer: the server's positions are only usable while its text is the text the server was told about.
        // (The document asked about was checked above.)
        if (id != doc) {
            if (docOf(rt, id)) |other| {
                if (target.changeSeq() != other.sent_seq) {
                    skipped += 1;
                    continue;
                }
            }
        }
        if (f.edits.len == 0) continue;

        const edits = try rt.gpa.alloc(core.Edit, f.edits.len);
        errdefer rt.gpa.free(edits);
        const body = target.text();
        for (f.edits, edits) |e, *o| {
            const a = lspOffset(body, encoding, e.start_line, e.start_col);
            const b = lspOffset(body, encoding, e.end_line, e.end_col);
            o.* = .{ .start = @min(a, b), .end = @max(a, b), .text = e.new_text };
        }
        // in order, so an edit that overlaps the one before it can be dropped
        std.sort.insertion(core.Edit, edits, {}, struct {
            fn lessThan(_: void, a: core.Edit, b: core.Edit) bool {
                return a.start < b.start;
            }
        }.lessThan);
        var keep: usize = 0;
        for (edits) |e| {
            if (keep > 0 and e.start < edits[keep - 1].end) continue; // overlaps the previous edit
            edits[keep] = e;
            keep += 1;
        }
        try plans.append(rt.gpa, .{ .id = id, .edits = edits, .count = keep });
    }

    var places: usize = 0;
    var edited_files: usize = 0;
    var unsaved = false;
    for (plans.items) |p| {
        if (p.count == 0) continue;
        const target = rt.ws.bufferOf(p.id) orelse {
            skipped += 1;
            continue;
        };
        try target.transact(p.edits[0..p.count], .keep);
        places += p.count;
        edited_files += 1;
        if (p.id != original) unsaved = true;
    }
    return .{ .places = places, .files = edited_files, .unsaved = unsaved, .skipped = skipped };
}

/// Called for each document in the server loop, after `takeRenameReply`. When the answer to the code action request in flight is in
/// (`client.session.takeCodeActions`) and the request is for this document: a request more than 5 seconds old is dropped; an answer
/// for a text that changed since it was asked sets "text changed while asking: no code actions" and drops the answer; an error sets "code actions failed: <message>"; no action with an edit sets "no code actions";
/// otherwise the reply is kept in `lsp.code_actions_ready`, with the document, the change-log number it was made for and the
/// session's encoding, and `takeCodeActions` hands its titles.
fn takeCodeActionsReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Runtime.Error!void {
    const pending = rt.lsp.code_actions orelse return;
    if (pending.doc != d.id) return; // left for that document's turn
    const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
    if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `code_actions` can ask again
        cancelCodeActionsRequest(rt, pending);
        rt.lsp.code_actions = null;
        return;
    }
    var r = client.session.takeCodeActions(pending.id) orelse return;
    rt.lsp.code_actions = null;

    var handed = false; // the reply belongs to `lsp.code_actions_ready` once it is made
    defer if (!handed) r.deinit(rt.gpa);
    if (ed.changeSeq() != pending.seq) {
        return rt.setNote("text changed while asking: no code actions", .{});
    }
    if (r.message.len > 0) return rt.setNote("code actions failed: {s}", .{r.message});
    if (r.actions.len == 0) return rt.setNote("no code actions", .{});

    const items = try rt.gpa.alloc(core.CodeActionItem, r.actions.len);
    errdefer rt.gpa.free(items);
    for (r.actions, items) |a, *it| it.* = .{ .title = a.title, .kind = a.kind, .preferred = a.preferred };

    freeCodeActionList(rt); // an older list nobody read (a request frees it too)
    rt.lsp.code_actions_ready = .{
        .doc = d.id,
        .seq = pending.seq,
        .encoding = client.session.encoding,
        .reply = r,
        .items = items,
    };
    handed = true;
    rt.redraw = true;
}

/// `.code_actions`: asks the server of the current document what it can do for the range of the primary selection (an empty range
/// at the caret when nothing is selected), recording the request in `lsp.code_actions`; the server loop keeps the answer
/// (`takeCodeActionsReply`). Like `requestFormatFor`: nothing without a ready server, the server is told the text as it is now
/// first, and a newer request replaces one in flight, cancelling it. A list that came and was not read is freed ("`takeCodeActions`"
/// hands it once, and `.code_action` needs it to apply).
pub fn requestCodeActions(rt: *Runtime) Runtime.Error!void {
    if (!completionReady(rt)) return;
    const id = rt.ws.currentId();
    const doc = docOf(rt, id) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;
    const ed = rt.ws.bufferOf(id) orelse return;

    // the server must have the text the range is in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const sel = ed.sels.items[ed.primary];
    const start = positionOf(text, client.session.encoding, sel.start());
    const end = positionOf(text, client.session.encoding, sel.end());
    const asked = try client.session.requestCodeActions(doc.uri, start.line, start.col, end.line, end.col);
    if (rt.lsp.code_actions) |old| cancelCodeActionsRequest(rt, old); // a newer request replaces it
    freeCodeActionList(rt); // a list nobody read goes: this request's answer replaces it
    rt.lsp.code_actions = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = asked,
        .seq = seq,
        .caret = sel.start(),
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// See `Runtime.takeCodeActions`: the items of the list the last answer kept, once, or null when there is no new list. They stay
/// valid until the next `.code_actions` or `.code_action`, which free the list.
pub fn takeCodeActions(rt: *Runtime) ?[]const core.CodeActionItem {
    const list = if (rt.lsp.code_actions_ready) |*l| l else return null;
    if (list.listed) return null;
    list.listed = true;
    return list.items;
}

/// Whether `.code_action` with this index would do something: a list with that many actions.
pub fn codeActionAvailable(rt: *const Runtime, index: usize) bool {
    const list = rt.lsp.code_actions_ready orelse return false;
    return index < list.items.len;
}

/// `.code_action = index`: applies the action of that index in the list the last `.code_actions` kept, with `applyReplyEdits`
/// (every file in one undo step; files not open are opened and left unsaved). An index past the end does nothing. A text that
/// changed since the list was asked for sets "text changed since the actions were listed: not applied" and nothing is applied (the
/// list is dropped: it can never apply to a later text). The list stays after an action is applied, so a second one from it is
/// refused with that note too; the next `.code_actions` frees it.
pub fn applyCodeAction(rt: *Runtime, index: usize) Runtime.Error!void {
    const list = if (rt.lsp.code_actions_ready) |*l| l else return;
    if (index >= list.items.len) return;
    const ed = rt.ws.bufferOf(list.doc) orelse {
        freeCodeActionList(rt);
        return;
    };
    if (ed.changeSeq() != list.seq) {
        freeCodeActionList(rt);
        return rt.setNote("text changed since the actions were listed: not applied", .{});
    }
    _ = try applyReplyEdits(rt, list.doc, list.encoding, list.reply.actions[index].files);
    rt.redraw = true;
}

/// `.rename`: asks the server to rename the name under the caret (`Session.requestRename`), recorded in `lsp.rename`; the server
/// loop applies the answer (`takeRenameReply`). Like `requestReferences`: nothing without a ready server or with more than one
/// caret, an empty new name does nothing, and the server is told the text as it is now first.
pub fn requestRename(rt: *Runtime, new_name: []const u8) Runtime.Error!void {
    if (new_name.len == 0) return;
    if (!completionReady(rt)) return;
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return;
    const doc = docOf(rt, rt.ws.currentId()) orelse return;
    const client = serverClient(rt, doc.lang) orelse return;

    // the server must have the text the caret is in: the debounce does not stand in the way here
    const seq = ed.changeSeq();
    if (seq != doc.sent_seq and !try sendText(rt, doc, ed, client)) return;

    const text = ed.text();
    const caret = ed.sels.items[ed.primary].head;
    const at = positionOf(text, client.session.encoding, caret);
    const id = try client.session.requestRename(doc.uri, at.line, at.col, new_name);
    if (rt.lsp.rename) |old| cancelRenameRequest(rt, old); // a newer request replaces it
    rt.lsp.rename = .{
        .doc = doc.id,
        .lang = doc.lang,
        .id = id,
        .seq = seq,
        .caret = caret,
        .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
    };
    client.update(); // the request goes out now, not at the next poll
}

/// See `Runtime.wordAtCaret`.
pub fn wordAtCaret(rt: *Runtime, gpa: std.mem.Allocator) Runtime.Error!?[]u8 {
    const ed = rt.ws.current();
    if (ed.sels.items.len != 1) return null;
    const sel = ed.sels.items[ed.primary];
    if (sel.anchor != sel.head) return null; // a selection is not a caret

    const text = ed.text();
    const at = @min(sel.head, text.len());
    // The word starting at the caret wins over the one ending at it.
    if (at < text.len() and completion.isWordByte(text.byteAt(at))) {
        var start = at;
        while (start > 0 and completion.isWordByte(text.byteAt(start - 1))) start -= 1;
        var end = at;
        while (end < text.len() and completion.isWordByte(text.byteAt(end))) end += 1;
        return try text.copyRange(gpa, start, end);
    }
    if (at > 0 and completion.isWordByte(text.byteAt(at - 1))) {
        var start = at - 1;
        while (start > 0 and completion.isWordByte(text.byteAt(start - 1))) start -= 1;
        return try text.copyRange(gpa, start, at);
    }
    return null;
}
