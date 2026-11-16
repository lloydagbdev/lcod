//! The editor core as a host sees it: one handle with a few verbs, and nothing else of the core is for a host to touch.
//!
//!   - `run(command)` changes things, and `available(command)` says whether a command would do anything now;
//!   - `snapshot(&snap, rows, extra)` is how a host reads the editor, to paint it;
//!   - `poll()` and `events()` are how the editor says what happened on its own (a file reloaded, a conflict);
//!   - `buffers()`, `listDir(path)` and `currentPath()` are the lists a picker or a tree shows.
//! Every one is data in and data out, with ids and no pointers, so each is one request and one reply the day the core is
//! its own process. A host never holds a `Buffer` or a `Workspace`: this owns them.
//!
//! Underneath it is the layer that does the I/O: it opens, saves and reloads files, knows the root directory, lists
//! directories, and watches the open files for changes made by someone else. It sits above the pure tier (`Buffer`,
//! `Workspace`), which it drives, and below the hosts, which then only do UI: a file picker or a tree asks for `listDir`,
//! picks a path and runs `.file = .{ .open = path }`; a status line shows what the snapshot says (`conflict`); a toast
//! shows the `events`.
//!
//! It takes the `std.Io` from whoever builds it and owns no thread and no loop. Watching is polling: the host calls
//! `poll` every frame or tick and the runtime does the work at most every `poll_interval_ms`. A change to a file whose
//! buffer has no unsaved changes is loaded silently (an `Event.reloaded`); a change under unsaved edits is never
//! applied: the buffer is marked in conflict (an `Event.conflict`) and `save` refuses until the host runs
//! `save_overwrite`, `reload` or `revert`.
//!
//! I/O that fails does not fail the command: nothing changes and an `Event.failed` says what and why, so a host has one
//! place to show it. Only running out of memory is an error.
const std = @import("std");
const core = @import("root.zig");
const ws_mod = @import("workspace.zig");
const Workspace = ws_mod.Workspace;
const Disk = ws_mod.Disk;
const syntax = @import("syntax");
const lsp = @import("lsp");
const dap = @import("dap");
const completion = @import("completion.zig");

/// What happened that a host may want to show. Ids, not pointers: the buffer may be gone by the time it is read.
pub const Event = union(enum) {
    /// A buffer was written to its file.
    saved: core.BufferId,
    /// A buffer was read again because its file changed on disk (it had no unsaved changes), or on a `reload`/`revert`.
    reloaded: core.BufferId,
    /// The file changed on disk, and the buffer has unsaved changes: it was left alone and marked in conflict.
    conflict: core.BufferId,
    /// The file is gone from disk. The buffer keeps its text and its path; a save writes the file again.
    deleted: core.BufferId,
    /// A file command did not happen. `id` is the buffer it was for, if there was one.
    failed: struct { op: Op, reason: Reason, id: ?core.BufferId },

    pub const Op = enum { open, save, save_as, reload, revert, set_root, list };
    pub const Reason = enum {
        not_found,
        access_denied,
        is_directory,
        not_a_directory,
        /// The file already exists (`save_as` refuses to overwrite).
        exists,
        /// The file changed on disk since it was read: `save` refuses, `save_overwrite` does not.
        changed_on_disk,
        /// The buffer has unsaved changes, and `reload` would throw them away.
        unsaved_changes,
        /// The buffer has no file: `save` has nowhere to write (a host asks for a name and runs `save_as`).
        no_path,
        too_big,
        /// The file is not valid UTF-8 (binary, or another encoding): the editor's text is UTF-8.
        not_utf8,
        io,
    };
};

pub const DirEntry = struct {
    /// Owned by the listing: free it with `Runtime.freeListing`.
    name: []u8,
    kind: Kind,

    pub const Kind = enum { directory, file, other };
};

/// The most a file can be and still be opened.
pub const max_file_size: usize = 256 * 1024 * 1024;

/// The parser of one buffer, and how far into the buffer's change log it has been told.
const SyntaxEntry = struct {
    id: core.BufferId,
    lang: syntax.Lang,
    sx: syntax.Syntax,
    /// The change-log sequence number the parser is up to date with; null until it has seen the buffer.
    seq: ?u64,
    /// The tree generation whose colours were last set.
    gen: u64 = 0,
    too_big: bool = false,
};

/// A completion request that has gone to the server and not come back: which buffer, the id it got, the change-log number the text had
/// when it was asked, and where the word being completed starts (a byte offset in the text at that time).
/// A hover or definition request in flight.
const PendingNav = struct {
    doc: core.BufferId,
    id: i64,
    /// The buffer's change-log number and caret when it was asked: the answer is dropped when the text has changed.
    seq: u64,
    caret: usize,
    asked: i96,
};

/// Where a jump to a definition came from.
const Jump = struct { buffer: core.BufferId, offset: usize };

const PendingCompletion = struct {
    doc: core.BufferId,
    id: i64,
    seq: u64,
    anchor: usize,
    /// When it was asked (monotonic nanoseconds), so one that never comes back is given up on.
    asked: i96,
};

/// One language server (per language), started when the first file of its language is open. `client` is null when it could not
/// be started (not installed) or has gone: it is not tried again.
const LspServer = struct {
    lang: syntax.Lang,
    client: ?*lsp.Client,
};

/// A buffer the language server of its language has been told about.
const LspDoc = struct {
    id: core.BufferId,
    lang: syntax.Lang,
    uri: []u8,
    /// The version the server last heard.
    version: i64 = 0,
    opened: bool = false,
    /// The buffer's change-log number at the time of the last send: diagnostics are placed only while the text is still that.
    sent_seq: u64 = 0,
    /// When the buffer first differed from what the server heard, for the debounce.
    dirty_since: ?i96 = null,
    /// The texts of the diagnostics now shown (the decorations carry the index).
    messages: [][]u8 = &.{},
};

/// How long the text must be quiet before it is sent to the server: typing does not cost a full-text message per keystroke.
const lsp_quiet_ns: i96 = 150 * std.time.ns_per_ms;

fn languageId(lang: syntax.Lang) []const u8 {
    return switch (lang) {
        .zig => "zig",
        .c => "c",
        .json => "json",
    };
}

/// The text from byte `at` as one piece, for the parser (whatever the storage keeps it in).
fn chunkOf(ctx: *const anyopaque, at: usize) []const u8 {
    const ed: *const core.Buffer = @ptrCast(@alignCast(ctx));
    const text = ed.text();
    if (at >= text.len()) return &.{};
    var parts = text.chunks(at, text.len());
    return parts.next() orelse &.{};
}

/// A colour group of the grammar's queries, as one of the few classes a theme knows.
fn classOf(group: syntax.Group) core.SyntaxClass {
    return switch (group) {
        .comment => .comment,
        .string => .string,
        .number, .constant => .number,
        .keyword => .keyword,
        .function => .function,
        .type => .type,
        .property => .variable,
        .operator => .operator,
        .punctuation => .punctuation,
    };
}

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Owned here. Not for hosts: they go through the methods below.
    ws: Workspace,
    /// Absolute, normalized, no trailing separator. Relative paths in commands are relative to it.
    root: []u8,
    pending: std.ArrayList(Event) = .empty,
    /// The syntax highlighting of the buffers whose file has a language: one parser each, kept up to date from the buffer's
    /// change log. Off when `syntax_enabled` is false (a host or a test that does not want it).
    syntaxes: std.ArrayList(SyntaxEntry) = .empty,
    syntax_enabled: bool = true,
    /// A parse was left unfinished: call `poll` again soon (see `busy`).
    syntax_busy: bool = false,
    /// Language servers: off unless the host turns them on (`FUGON_NO_LSP` in a host's environment keeps them off). The command to
    /// start for each language can be replaced (`lsp_commands`); a language with none has no server.
    lsp_enabled: bool = false,
    lsp_commands: std.EnumArray(syntax.Lang, ?[]const []const u8) = .init(.{ .zig = &.{"zls"}, .c = &.{"clangd"}, .json = null }),
    lsp_servers: std.ArrayList(LspServer) = .empty,
    lsp_docs: std.ArrayList(LspDoc) = .empty,
    /// The completion request in flight, if any (a newer request replaces it).
    lsp_completion: ?PendingCompletion = null,
    /// Ask for completions while typing (`.auto_complete` switches it; off at first, not kept).
    lsp_auto_complete: bool = false,
    /// The hover and definition requests in flight (a newer one replaces it).
    lsp_hover: ?PendingNav = null,
    lsp_definition: ?PendingNav = null,
    /// What the server said about the place under the caret, shown until the text or the caret changes: the text (owned, empty for none) and
    /// where it was said (buffer, caret, change-log number).
    hover_text: []u8 = &.{},
    hover_doc: ?core.BufferId = null,
    hover_caret: usize = 0,
    hover_seq: u64 = 0,
    /// Where the jumps to definitions came from, most recent last (`.definition_back` pops).
    jumps: std.ArrayList(Jump) = .empty,
    /// A word for the host to show once (`takeNote`): "no definition found", "completion as you type on". Owned.
    note: []u8 = &.{},
    note_new: bool = false,
    /// Debugging: off unless the host turns it on (`FUGON_NO_DAP` keeps it off; `FUGON_DAP` replaces the adapter's command). `dap_client` is
    /// the adapter while a debug session lasts, null otherwise. `dap_message` is the debugger's last words for the status line (owned),
    /// kept after the session ends so the host can say how it ended. `dap_stops` is the session's stop counter last acted on, and
    /// `dap_exec` the buffer that holds the execution mark. `dap_synced` lists the buffers whose breakpoints the adapter has been given.
    dap_enabled: bool = false,
    dap_command: []const []const u8 = &.{"lldb-dap"},
    dap_client: ?*dap.Client = null,
    dap_message: []u8 = &.{},
    dap_stops: u64 = 0,
    dap_exec: ?core.BufferId = null,
    dap_synced: std.ArrayList(core.BufferId) = .empty,
    /// What a service changed (colours arrived), so a host with nothing else to draw still redraws (see `takeRedraw`).
    redraw: bool = false,
    /// How often `poll` looks at the disk.
    poll_interval_ms: u32 = 500,
    last_poll: ?std.Io.Timestamp = null,

    pub const Error = error{OutOfMemory};

    /// `root` is a directory path, absolute or relative to the process's working directory. It is not touched until
    /// something is opened, so a root that does not exist is only noticed then. The workspace starts with one buffer, named
    /// `name` and holding `contents`; the first file opened replaces it if nothing was typed into it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, contents: []const u8) !Runtime {
        var ws = try Workspace.init(gpa, name, contents);
        errdefer ws.deinit();
        const abs = try absolute(gpa, io, root);
        return .{ .gpa = gpa, .io = io, .ws = ws, .root = abs };
    }

    pub fn deinit(rt: *Runtime) void {
        rt.gpa.free(rt.hover_text);
        rt.gpa.free(rt.note);
        rt.jumps.deinit(rt.gpa);
        if (rt.dap_client) |c| c.deinit();
        rt.gpa.free(rt.dap_message);
        rt.dap_synced.deinit(rt.gpa);
        for (rt.lsp_docs.items) |*d| rt.freeDoc(d);
        rt.lsp_docs.deinit(rt.gpa);
        for (rt.lsp_servers.items) |sv| if (sv.client) |c| c.deinit();
        rt.lsp_servers.deinit(rt.gpa);
        for (rt.syntaxes.items) |*e| e.sx.deinit();
        rt.syntaxes.deinit(rt.gpa);
        rt.ws.deinit();
        rt.gpa.free(rt.root);
        rt.pending.deinit(rt.gpa);
    }

    /// Turns the language servers on, unless the environment says not to (`FUGON_NO_LSP` set), and lets the environment name the
    /// server to run for a language (`FUGON_LSP_ZIG`, `FUGON_LSP_C`: a command line, split at spaces). The host calls it at startup
    /// with its environment; `arena` keeps the commands for as long as the runtime lives.
    pub fn configureServers(rt: *Runtime, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
        rt.lsp_enabled = env.get("FUGON_NO_LSP") == null;
        rt.dap_enabled = env.get("FUGON_NO_DAP") == null;
        if (env.get("FUGON_DAP")) |line| {
            var argv: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            while (words.next()) |w| try argv.append(arena, w);
            if (argv.items.len > 0) rt.dap_command = argv.items;
        }
        const vars = [_]struct { name: []const u8, lang: syntax.Lang }{ .{ .name = "FUGON_LSP_ZIG", .lang = .zig }, .{ .name = "FUGON_LSP_C", .lang = .c } };
        for (vars) |v| {
            const line = env.get(v.name) orelse continue;
            var argv: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            while (words.next()) |w| try argv.append(arena, w);
            if (argv.items.len > 0) rt.lsp_commands.set(v.lang, argv.items);
        }
    }

    // ---- reading ----

    /// Brings `snap` up to date for a view of `visible` rows (and `extra` partly visible ones): the current buffer's rows,
    /// carets and modes, and its name, file and state. True if anything changed since the last call.
    pub fn snapshot(rt: *Runtime, snap: *core.Snapshot, visible: usize, extra: usize) !bool {
        const ed = rt.ws.current();
        const rows_changed = try snap.update(ed, visible, extra);
        const id = rt.ws.currentId();
        const meta_changed = try snap.setMeta(.{
            .name = rt.ws.currentName(),
            .path = rt.ws.pathOf(id),
            .dirty = ed.isDirty(),
            .conflict = rt.ws.conflictOf(id),
            .index = rt.ws.currentIndex(),
            .count = rt.ws.count(),
        });
        const diag_changed = try snap.setDiagnostic(rt.diagnosticAtCaret(id, ed));
        const debug_changed = try snap.setDebug(rt.debugStatus());
        const hover_changed = try snap.setHover(rt.hoverShown());
        return rows_changed or meta_changed or diag_changed or debug_changed or hover_changed;
    }

    /// The most serious diagnostic the language server gave for where the primary caret is, with its text.
    fn diagnosticAtCaret(rt: *const Runtime, id: core.BufferId, ed: *core.Buffer) ?@import("snapshot.zig").Diagnostic {
        const doc = for (rt.lsp_docs.items) |*d| {
            if (d.id == id) break d;
        } else return null;
        const head = ed.sels.items[ed.primary].head;
        var best: ?core.Decoration = null;
        for (ed.decos.get(.diagnostics).items) |d| {
            if (head < d.start or head > d.end) continue;
            if (best == null or diagRank(d.kind) > diagRank(best.?.kind)) best = d;
        }
        const d = best orelse return null;
        if (d.id >= doc.messages.len) return null;
        return .{ .kind = d.kind, .message = doc.messages[d.id] };
    }

    fn diagRank(k: core.DecorationKind) u8 {
        return switch (k) {
            .diagnostic_error => 4,
            .diagnostic_warning => 3,
            .diagnostic_info => 2,
            .diagnostic_hint => 1,
            else => 0,
        };
    }

    /// The open buffers in the order they were opened, for a picker or a tab bar. The caller frees the slice; the names and
    /// paths in it are borrowed and valid until the next command.
    pub fn buffers(rt: *const Runtime, gpa: std.mem.Allocator) ![]core.BufferInfo {
        return rt.ws.buffers(gpa);
    }

    /// The current buffer's file (absolute), if it has one. Valid until the next command.
    pub fn currentPath(rt: *const Runtime) ?[]const u8 {
        return rt.ws.pathOf(rt.ws.currentId());
    }

    /// What a copy puts on the clipboard: the selected text (several selections one per line), or null when nothing is
    /// selected. The caller frees it. The clipboard itself is the host's: this only says what goes on it.
    pub fn copyText(rt: *const Runtime, gpa: std.mem.Allocator) !?[]u8 {
        return rt.ws.current().selectedText(gpa);
    }

    /// A cut: the same text as `copyText`, and the selections deleted (one undo step). Null, and nothing deleted, when
    /// nothing is selected. The host puts the text on the clipboard.
    pub fn cut(rt: *Runtime, gpa: std.mem.Allocator) !?[]u8 {
        const text = (try rt.copyText(gpa)) orelse return null;
        errdefer gpa.free(text);
        try rt.ws.run(.delete_selection);
        return text;
    }

    /// Where the search of the current buffer stands: whether there is one, how many matches, which is current.
    pub fn searchStatus(rt: *const Runtime) core.SearchStatus {
        return rt.ws.current().searchStatus();
    }

    /// What a service (tree-sitter, the language server, search) says about a buffer's text: see `decoration.zig`. A
    /// buffer that is gone ignores it.
    pub fn setDecorations(rt: *Runtime, id: core.BufferId, owner: core.DecorationOwner, items: []const core.Decoration) !void {
        if (rt.ws.bufferOf(id)) |ed| try ed.setDecorations(owner, items);
    }

    // ---- doing ----

    /// Runs a command: the file commands here, everything else on the workspace.
    pub fn run(rt: *Runtime, cmd: core.Command) Error!void {
        try rt.runCommand(cmd);
        rt.assignComments(); // a file opened or saved under another name has another kind of comment
        try rt.serviceSyntax(); // the text may have changed
        try rt.autoCompleteAfter(cmd);
    }

    fn runCommand(rt: *Runtime, cmd: core.Command) Error!void {
        switch (cmd) {
            .file => |f| switch (f) {
                .open => |p| _ = try rt.openFile(p),
                .save => try rt.save(false),
                .save_overwrite => try rt.save(true),
                .save_as => |p| try rt.saveAs(p),
                .reload => try rt.reload(false),
                .revert => try rt.reload(true),
                .set_root => |p| try rt.setRoot(p),
            },
            .complete => try rt.requestCompletion(null),
            .hover => try rt.requestHover(),
            .definition => try rt.requestDefinition(),
            .definition_back => try rt.jumpBack(),
            .auto_complete => try rt.toggleAutoComplete(),
            .debug_breakpoint, .debug_start, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => try rt.runDebug(cmd),
            else => try rt.ws.run(cmd),
        }
    }

    /// Whether `cmd` would do something right now.
    pub fn available(rt: *const Runtime, cmd: core.Command) bool {
        switch (cmd) {
            .file => |f| {
                const id = rt.ws.currentId();
                const has_path = rt.ws.pathOf(id) != null;
                const dirty = rt.ws.current().isDirty();
                const conflict = rt.ws.conflictOf(id);
                return switch (f) {
                    .open, .save_as, .set_root => true,
                    .save => has_path,
                    .save_overwrite => has_path and conflict,
                    .reload => has_path and !dirty,
                    .revert => has_path and (dirty or conflict),
                };
            },
            .complete => return rt.completionReady(),
            .hover, .definition => return rt.completionReady(), // the same: a server that has the document and is ready
            .definition_back => return rt.jumps.items.len > 0,
            .auto_complete => return true,
            .debug_breakpoint, .debug_start, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => return rt.debugAvailable(cmd),
            else => return rt.ws.available(cmd),
        }
    }

    /// Opens a file in a buffer, or switches to the buffer that already has it, and returns its id. A path that does not
    /// exist gives an empty buffer that creates the file when saved. Null if it failed (an `Event.failed` says why).
    pub fn open(rt: *Runtime, path: []const u8) Error!?core.BufferId {
        const id = try rt.openFile(path);
        rt.assignComments();
        try rt.serviceSyntax();
        return id;
    }

    fn openFile(rt: *Runtime, path: []const u8) Error!?core.BufferId {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);

        if (rt.ws.findByPath(abs)) |id| {
            try rt.ws.run(.{ .buffer = .{ .switch_to = id } });
            return id;
        }

        var disk: ?Disk = null;
        var bytes: []u8 = &.{};
        defer if (disk != null) rt.gpa.free(bytes);
        if (rt.read(abs)) |r| {
            bytes = r.bytes;
            disk = r.disk;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {}, // a new file
            else => |e| {
                try rt.fail(.open, e, null);
                return null;
            },
        }

        const name = rt.nameFor(abs);
        if (rt.ws.isPristineScratch()) {
            // the untouched first buffer is replaced by the first real file, rather than left behind
            const id = rt.ws.currentId();
            try rt.ws.setFile(id, abs, name, disk);
            try rt.ws.current().load(bytes);
            return id;
        }
        const id = try rt.ws.open(name, bytes);
        errdefer rt.ws.run(.{ .buffer = .close }) catch {};
        try rt.ws.setFile(id, abs, name, disk);
        return id;
    }

    fn save(rt: *Runtime, overwrite: bool) Error!void {
        const id = rt.ws.currentId();
        const path = rt.ws.pathOf(id) orelse return rt.failReason(.save, .no_path, id);
        if (!overwrite and (rt.ws.conflictOf(id) or rt.changedOnDisk(path, rt.ws.diskOf(id)))) {
            rt.ws.setConflict(id, true);
            return rt.failReason(.save, .changed_on_disk, id);
        }
        try rt.write(.save, id, path, null);
    }

    fn saveAs(rt: *Runtime, path: []const u8) Error!void {
        const id = rt.ws.currentId();
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        if (rt.statOf(abs)) |_| {
            return rt.failReason(.save_as, .exists, id);
        } else |err| switch (err) {
            error.NotFound => {},
            else => |e| return rt.fail(.save_as, e, id),
        }
        try rt.write(.save_as, id, abs, abs);
    }

    /// Writes the buffer to `path`; if `new_path` is given it becomes the buffer's file.
    fn write(rt: *Runtime, op: Event.Op, id: core.BufferId, path: []const u8, new_path: ?[]const u8) Error!void {
        const ed = rt.ws.bufferOf(id) orelse return;
        // the text is written piece by piece: it is not necessarily one slice
        var file = std.Io.Dir.cwd().createFile(rt.io, path, .{}) catch |err| return rt.fail(op, mapWriteError(err), id);
        defer file.close(rt.io);
        var parts = ed.text().chunks(0, ed.text().len());
        while (parts.next()) |part| {
            file.writeStreamingAll(rt.io, part) catch |err| return rt.fail(op, mapWriteError(err), id);
        }
        const disk = rt.statOf(path) catch null; // written, so a failed stat only means the next poll sees a change
        if (new_path) |p| {
            try rt.ws.setFile(id, p, rt.nameFor(p), disk);
        } else {
            rt.ws.setDisk(id, disk);
            rt.ws.setConflict(id, false);
        }
        ed.markSaved();
        rt.lspSaved(id);
        try rt.push(.{ .saved = id });
    }

    fn reload(rt: *Runtime, discard: bool) Error!void {
        const id = rt.ws.currentId();
        const op: Event.Op = if (discard) .revert else .reload;
        const path = rt.ws.pathOf(id) orelse return rt.failReason(op, .no_path, id);
        const ed = rt.ws.bufferOf(id) orelse return;
        if (!discard and ed.isDirty()) return rt.failReason(op, .unsaved_changes, id);
        try rt.reloadInto(op, id, path);
    }

    /// Reads the buffer's file again. A file that is gone is the `deleted` case, not a failure.
    fn reloadInto(rt: *Runtime, op: Event.Op, id: core.BufferId, path: []const u8) Error!void {
        const ed = rt.ws.bufferOf(id) orelse return;
        const r = rt.read(path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {
                rt.ws.setDisk(id, null);
                return rt.push(.{ .deleted = id });
            },
            else => |e| return rt.fail(op, e, id),
        };
        defer rt.gpa.free(r.bytes);
        try ed.load(r.bytes);
        rt.ws.setDisk(id, r.disk);
        rt.ws.setConflict(id, false);
        try rt.push(.{ .reloaded = id });
    }

    fn setRoot(rt: *Runtime, path: []const u8) Error!void {
        const abs = try rt.resolve(path);
        errdefer rt.gpa.free(abs);
        var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{}) catch |err| {
            rt.gpa.free(abs);
            return rt.fail(.set_root, mapOpenError(err), null);
        };
        dir.close(rt.io);
        // names first: they are the only thing here that can run out of memory after the root has changed
        const old = rt.root;
        rt.root = abs;
        errdefer rt.root = old;
        const infos = try rt.ws.buffers(rt.gpa);
        defer rt.gpa.free(infos);
        for (infos) |info| {
            if (info.path) |p| try rt.ws.setName(info.id, rt.nameFor(p));
        }
        rt.gpa.free(old);
    }

    // ---- language servers ----

    fn serverFor(rt: *Runtime, lang: syntax.Lang) Error!?*lsp.Client {
        for (rt.lsp_servers.items) |sv| {
            if (sv.lang == lang) return sv.client;
        }
        const argv = rt.lsp_commands.get(lang) orelse return null;
        // started once; one that cannot be (not installed) is remembered as such
        const client = lsp.Client.start(rt.gpa, rt.io, argv, rt.root, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        try rt.lsp_servers.append(rt.gpa, .{ .lang = lang, .client = client });
        return client;
    }

    fn freeDoc(rt: *Runtime, d: *LspDoc) void {
        for (d.messages) |m| rt.gpa.free(m);
        rt.gpa.free(d.messages);
        rt.gpa.free(d.uri);
    }

    fn docOf(rt: *Runtime, id: core.BufferId) ?*LspDoc {
        for (rt.lsp_docs.items) |*d| {
            if (d.id == id) return d;
        }
        return null;
    }

    /// The server hears of a save.
    fn lspSaved(rt: *Runtime, id: core.BufferId) void {
        const doc = rt.docOf(id) orelse return;
        if (!doc.opened) return;
        const client = rt.serverClient(doc.lang) orelse return;
        client.session.didSave(doc.uri) catch {};
    }

    fn serverClient(rt: *const Runtime, lang: syntax.Lang) ?*lsp.Client {
        for (rt.lsp_servers.items) |sv| {
            if (sv.lang == lang) return sv.client;
        }
        return null;
    }

    /// Tells the server the buffer's whole text as it is now, as the document's next version. The caller has found that the text
    /// differs from what the server heard; this clears the debounce.
    fn sendText(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Error!void {
        const text = try ed.text().toOwned(rt.gpa);
        defer rt.gpa.free(text);
        d.version += 1;
        d.sent_seq = ed.changeSeq();
        d.dirty_since = null;
        try client.session.didChange(d.uri, d.version, text);
    }

    /// Keeps the language servers in step with the buffers: starts a server for a language the first time a file of it is open,
    /// tells it about each buffer (opened, changed after the text has been quiet a moment, saved, closed), listens to it, and turns
    /// what it says about a document (its diagnostics) into decorations.
    fn serviceLsp(rt: *Runtime) Error!void {
        if (!rt.lsp_enabled) return;
        // documents whose buffer is gone, or is no longer a file of that language, are closed
        var k = rt.lsp_docs.items.len;
        while (k > 0) {
            k -= 1;
            const d = &rt.lsp_docs.items[k];
            const keep = if (rt.ws.bufferOf(d.id) != null) blk: {
                const path = rt.ws.pathOf(d.id) orelse break :blk false;
                break :blk syntax.langForPath(path) == d.lang;
            } else false;
            if (keep) continue;
            if (d.opened) {
                if (rt.serverClient(d.lang)) |c| c.session.didClose(d.uri) catch {};
            }
            if (rt.ws.bufferOf(d.id)) |ed| ed.setDecorations(.diagnostics, &.{}) catch {};
            rt.freeDoc(d);
            _ = rt.lsp_docs.orderedRemove(k);
        }
        // a buffer with a language that has a server gets a document
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const id = rt.ws.idAt(i);
            const path = rt.ws.pathAtIndex(i) orelse continue;
            const lang = syntax.langForPath(path) orelse continue;
            if (rt.lsp_commands.get(lang) == null) continue;
            if (rt.docOf(id) != null) continue;
            const uri = lsp.proto.pathToUri(rt.gpa, path) catch return error.OutOfMemory;
            errdefer rt.gpa.free(uri);
            try rt.lsp_docs.append(rt.gpa, .{ .id = id, .lang = lang, .uri = uri });
        }
        // each server is started when a document needs it, listened to, and its documents brought up to date
        const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
        for (rt.lsp_docs.items) |*d| {
            const client = (try rt.serverFor(d.lang)) orelse continue;
            if (client.dead()) {
                // the server went away: it is not started again, and what it said is no longer true
                client.deinit();
                for (rt.lsp_servers.items) |*sv| {
                    if (sv.lang == d.lang) sv.client = null;
                }
                for (rt.lsp_docs.items) |*o| {
                    if (o.lang == d.lang) {
                        o.opened = false;
                        if (rt.ws.bufferOf(o.id)) |ed| ed.setDecorations(.diagnostics, &.{}) catch {};
                    }
                }
                continue;
            }
        }
        for (rt.lsp_servers.items) |sv| if (sv.client) |c| c.update();
        for (rt.lsp_docs.items) |*d| {
            const client = rt.serverClient(d.lang) orelse continue;
            if (!client.ready()) continue;
            const ed = rt.ws.bufferOf(d.id) orelse continue;
            const seq = ed.changeSeq();
            if (!d.opened) {
                const text = try ed.text().toOwned(rt.gpa);
                defer rt.gpa.free(text);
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
                    try rt.sendText(d, ed, client);
                }
            }
            try rt.takeCompletionReply(d, ed, client);
            try rt.takeNavigationReplies(d, ed, client);
            if (client.session.takePublished(d.uri)) |taken| {
                var p = taken;
                defer p.deinit(rt.gpa);
                // what the server says is about the text it heard; it is placed only if that is still the text
                const fresh = (p.version == null or p.version.? == d.version) and ed.changeSeq() == d.sent_seq;
                if (fresh) try rt.placeDiagnostics(d, ed, client.session.encoding, p);
            }
        }
        // what was queued goes out now, not at the next call
        for (rt.lsp_servers.items) |sv| if (sv.client) |c| c.update();
    }

    // ---- completion ----

    /// Whether `.complete` would do something: language servers are on, the current buffer has a document the server has been told
    /// about, and the server has finished starting.
    fn completionReady(rt: *const Runtime) bool {
        if (!rt.lsp_enabled) return false;
        const id = rt.ws.currentId();
        const doc = for (rt.lsp_docs.items) |*d| {
            if (d.id == id) break d;
        } else return false;
        if (!doc.opened) return false;
        const client = rt.serverClient(doc.lang) orelse return false;
        return client.ready();
    }

    /// `.complete`: asks the server for completions at the primary caret of the current buffer. Nothing when `completionReady` is
    /// false or the buffer has more than one caret. The server must have the text as it is now: when the buffer has changed since
    /// the server was last told (the debounce has not run out), it is told at once, before the request. The word being completed
    /// is the run of word bytes (`completion.isWordByte`) before the caret on its line; its start is the anchor. The position goes
    /// in the encoding the session negotiated (`lsp.proto.utf16Col` for UTF-16). A newer request replaces one in flight.
    /// `trigger` is the character that was just typed when that is what asks (`.`), else null.
    fn requestCompletion(rt: *Runtime, trigger: ?u8) Error!void {
        if (!rt.completionReady()) return;
        const ed = rt.ws.current();
        if (ed.sels.items.len != 1) return;
        const doc = rt.docOf(rt.ws.currentId()) orelse return;
        const client = rt.serverClient(doc.lang) orelse return;

        // the server must have the text the caret and the word are in: the debounce does not stand in the way here
        const seq = ed.changeSeq();
        if (seq != doc.sent_seq) try rt.sendText(doc, ed, client);

        const text = ed.text();
        const caret = ed.sels.items[ed.primary].head;
        const line = text.lineOf(caret);
        const line_start = text.lineStart(line);
        var anchor = caret;
        while (anchor > line_start and completion.isWordByte(text.byteAt(anchor - 1))) anchor -= 1;

        // the column counts what the session negotiated (UTF-16 is the protocol's default)
        const col = switch (client.session.encoding) {
            .utf8 => caret - line_start,
            .utf16 => lsp.proto.utf16Col(text.line(line), caret - line_start),
        };
        const id = try client.session.requestCompletion(doc.uri, line, col, trigger);
        rt.lsp_completion = .{
            .doc = doc.id,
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
    fn takeCompletionReply(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Error!void {
        const pending = rt.lsp_completion orelse return;
        if (pending.doc != d.id) return;
        const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
        if (now - pending.asked > 5 * std.time.ns_per_s) { // never answered: give up, so `complete` can ask again
            rt.lsp_completion = null;
            return;
        }
        var c = client.session.takeCompletion(pending.id) orelse return;
        defer c.deinit(rt.gpa);
        rt.lsp_completion = null;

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
    fn placeDiagnostics(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, encoding: lsp.Encoding, p: lsp.Published) Error!void {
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

    // ---- syntax ----

    /// The steps of parsing a buffer gets per call before it yields: a slice small enough to keep typing smooth, so a big file
    /// is coloured over several calls.
    const syntax_budget = 60_000;

    /// Keeps the highlighting of every buffer that has a language up to date: tells its parser what changed (from the buffer's
    /// change log), parses a slice, and when a tree is done sets the colours as `syntax` decorations.
    fn serviceSyntax(rt: *Runtime) Error!void {
        rt.syntax_busy = false;
        if (!rt.syntax_enabled) return;
        // parsers whose buffer is gone, or no longer has that language (it was saved under another name), go
        var k = rt.syntaxes.items.len;
        while (k > 0) {
            k -= 1;
            const e = &rt.syntaxes.items[k];
            const keep = if (rt.ws.bufferOf(e.id) != null) blk: {
                const path = rt.ws.pathOf(e.id) orelse break :blk false;
                break :blk syntax.langForPath(path) == e.lang;
            } else false;
            if (keep) continue;
            if (rt.ws.bufferOf(e.id)) |ed| ed.setDecorations(.syntax, &.{}) catch {};
            e.sx.deinit();
            _ = rt.syntaxes.orderedRemove(k);
        }
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const id = rt.ws.idAt(i);
            const path = rt.ws.pathAtIndex(i) orelse continue;
            const lang = syntax.langForPath(path) orelse continue;
            const ed = rt.ws.bufferOf(id) orelse continue;
            try rt.syntaxFor(id, lang, ed);
        }
    }

    fn syntaxFor(rt: *Runtime, id: core.BufferId, lang: syntax.Lang, ed: *core.Buffer) Error!void {
        var entry: *SyntaxEntry = undefined;
        for (rt.syntaxes.items) |*e| {
            if (e.id == id) {
                entry = e;
                break;
            }
        } else {
            const sx = syntax.Syntax.init(rt.gpa, lang) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return, // a grammar that does not load: the buffer stays plain
            };
            try rt.syntaxes.append(rt.gpa, .{ .id = id, .lang = lang, .sx = sx, .seq = null });
            entry = &rt.syntaxes.items[rt.syntaxes.items.len - 1];
        }
        if (ed.text().len() > syntax.max_bytes) {
            // too big to colour: whatever was is gone
            if (!entry.too_big) {
                entry.too_big = true;
                entry.sx.dropTree();
                try ed.setDecorations(.syntax, &.{});
            }
            return;
        }
        entry.too_big = false;

        const src: syntax.Source = .{ .ctx = ed, .chunkFn = chunkOf };
        // tell the parser what changed since it last looked
        const now = ed.changeSeq();
        if (entry.seq == null) {
            entry.sx.sync(&.{}, true);
        } else if (entry.seq.? != now) {
            if (ed.changesSince(entry.seq.?)) |changes| {
                const edits = try rt.gpa.alloc(syntax.Edit, changes.len);
                defer rt.gpa.free(edits);
                for (changes, edits) |c, *e| e.* = .{
                    .start_byte = c.start,
                    .old_end_byte = c.old_end,
                    .new_end_byte = c.new_end,
                    .start_row = c.start_pt.row,
                    .start_col = c.start_pt.col,
                    .old_end_row = c.old_end_pt.row,
                    .old_end_col = c.old_end_pt.col,
                    .new_end_row = c.new_end_pt.row,
                    .new_end_col = c.new_end_pt.col,
                };
                entry.sx.sync(edits, false);
            } else {
                entry.sx.sync(&.{}, true); // the log does not reach back that far, or the text was loaded again
            }
        }
        entry.seq = now;

        if (entry.sx.work(src, syntax_budget)) rt.syntax_busy = true;
        if (entry.gen == entry.sx.gen) return; // no new tree: the colours are the ones moved through the edits
        entry.gen = entry.sx.gen;
        try rt.publishSyntax(entry, src, ed);
    }

    fn publishSyntax(rt: *Runtime, entry: *SyntaxEntry, src: syntax.Source, ed: *core.Buffer) Error!void {
        var spans: std.ArrayList(syntax.Span) = .empty;
        defer spans.deinit(rt.gpa);
        try entry.sx.highlights(src, 0, ed.text().len(), &spans);
        var flat: std.ArrayList(syntax.Span) = .empty;
        defer flat.deinit(rt.gpa);
        try syntax.flatten(rt.gpa, spans.items, &flat);
        const decos = try rt.gpa.alloc(core.Decoration, flat.items.len);
        defer rt.gpa.free(decos);
        for (flat.items, decos) |sp, *d| d.* = .{ .start = sp.start, .end = sp.end, .kind = .syntax, .class = classOf(sp.group) };
        try ed.setDecorations(.syntax, decos);
        rt.redraw = true;
    }

    // ---- comments ----

    /// What starts a line comment in a file of this name, by its extension; "" for one with no known kind (the buffer then has nothing to toggle).
    pub fn commentPrefixFor(path: []const u8) []const u8 {
        const ext = std.fs.path.extension(std.fs.path.basename(path));
        const slashes = [_][]const u8{ ".zig", ".zon", ".c", ".h", ".cc", ".cpp", ".hpp", ".rs", ".go", ".js", ".ts", ".java", ".cs", ".swift", ".kt", ".jsonc" };
        const hashes = [_][]const u8{ ".py", ".sh", ".bash", ".toml", ".yml", ".yaml", ".rb", ".nix", ".conf", ".mk" };
        const dashes = [_][]const u8{ ".lua", ".sql", ".hs" };
        for (slashes) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return "//";
        for (hashes) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return "#";
        for (dashes) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return "--";
        return "";
    }

    /// Gives every buffer the comment prefix of its file's kind (`commentPrefixFor`): none for a buffer with no file.
    fn assignComments(rt: *Runtime) void {
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const ed = rt.ws.bufferOf(rt.ws.idAt(i)) orelse continue;
            const want = if (rt.ws.pathAtIndex(i)) |p| commentPrefixFor(p) else "";
            if (!std.mem.eql(u8, ed.comment_prefix, want)) ed.comment_prefix = want;
        }
    }

    // ---- navigation ----

    /// A word for the host to say once, or null when there is none since the last call. Valid until the next command or poll.
    pub fn takeNote(rt: *Runtime) ?[]const u8 {
        if (!rt.note_new) return null;
        rt.note_new = false;
        return rt.note;
    }

    /// Sets the note (`takeNote`).
    fn setNote(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error!void {
        const text = try std.fmt.allocPrint(rt.gpa, fmt, args);
        rt.gpa.free(rt.note);
        rt.note = text;
        rt.note_new = true;
        rt.redraw = true;
    }

    /// The hover text to show now: `hover_text` while the current buffer is the one it was said for, its caret and its text are as they were
    /// (`changeSeq` and the primary caret unchanged), and "" otherwise.
    fn hoverShown(rt: *const Runtime) []const u8 {
        const id = rt.hover_doc orelse return "";
        if (id != rt.ws.currentId()) return "";
        const ed = rt.ws.current();
        if (ed.sels.items[ed.primary].head != rt.hover_caret) return "";
        if (ed.changeSeq() != rt.hover_seq) return "";
        return rt.hover_text;
    }

    /// `.hover`: asks the server what it says about the primary caret of the current buffer (like `requestCompletion`: nothing when
    /// `completionReady` is false or there is more than one caret; the server is told the text as it is now first; the position goes in the
    /// session's encoding). Records the request in `lsp_hover` with the buffer's `changeSeq` and caret.
    fn requestHover(rt: *Runtime) Error!void {
        if (!rt.completionReady()) return;
        const ed = rt.ws.current();
        if (ed.sels.items.len != 1) return;
        const doc = rt.docOf(rt.ws.currentId()) orelse return;
        const client = rt.serverClient(doc.lang) orelse return;

        const seq = ed.changeSeq();
        if (seq != doc.sent_seq) try rt.sendText(doc, ed, client);

        const text = ed.text();
        const caret = ed.sels.items[ed.primary].head;
        const line = text.lineOf(caret);
        const line_start = text.lineStart(line);
        const col = switch (client.session.encoding) {
            .utf8 => caret - line_start,
            .utf16 => lsp.proto.utf16Col(text.line(line), caret - line_start),
        };
        const id = try client.session.requestHover(doc.uri, line, col);
        rt.lsp_hover = .{
            .doc = doc.id,
            .id = id,
            .seq = seq,
            .caret = caret,
            .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
        };
        client.update(); // the request goes out now, not at the next poll
    }

    /// `.definition`: the same with `Session.requestDefinition`, recorded in `lsp_definition`.
    fn requestDefinition(rt: *Runtime) Error!void {
        if (!rt.completionReady()) return;
        const ed = rt.ws.current();
        if (ed.sels.items.len != 1) return;
        const doc = rt.docOf(rt.ws.currentId()) orelse return;
        const client = rt.serverClient(doc.lang) orelse return;

        const seq = ed.changeSeq();
        if (seq != doc.sent_seq) try rt.sendText(doc, ed, client);

        const text = ed.text();
        const caret = ed.sels.items[ed.primary].head;
        const line = text.lineOf(caret);
        const line_start = text.lineStart(line);
        const col = switch (client.session.encoding) {
            .utf8 => caret - line_start,
            .utf16 => lsp.proto.utf16Col(text.line(line), caret - line_start),
        };
        const id = try client.session.requestDefinition(doc.uri, line, col);
        rt.lsp_definition = .{
            .doc = doc.id,
            .id = id,
            .seq = seq,
            .caret = caret,
            .asked = std.Io.Timestamp.now(rt.io, .awake).nanoseconds,
        };
        client.update(); // the request goes out now, not at the next poll
    }

    /// Called for each document in the server loop, after `takeCompletionReply`. When the answer to the hover request in flight is in
    /// (`client.session.takeHover`) and the request is for this document: unless the text or the caret changed since it was asked, or it is
    /// more than 5 seconds old, the text (`Hover.text`) becomes `hover_text` (with the document, caret and `changeSeq` it was asked at) and
    /// `redraw` is set; an empty text sets the note "nothing to say here". The same for the definition request: the first `Place` is opened
    /// (`uriToPath`, then `openFile`; the column is converted from the session's encoding with `lspOffset`), the caret goes there (the view
    /// follows), and where it came from (current buffer, caret offset) is pushed on `jumps` first; no places sets the note "no definition found";
    /// a file that cannot be opened sets "cannot open <path>". Without either request in flight it does nothing.
    fn takeNavigationReplies(rt: *Runtime, d: *LspDoc, ed: *core.Buffer, client: *lsp.Client) Error!void {
        if (rt.lsp_hover == null and rt.lsp_definition == null) return;
        const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;

        if (rt.lsp_hover) |pending| {
            if (pending.doc == d.id) {
                if (now - pending.asked > 5 * std.time.ns_per_s) {
                    // never answered: give up, so `hover` can ask again
                    rt.lsp_hover = null;
                } else if (client.session.takeHover(pending.id)) |taken| {
                    var h = taken;
                    defer h.deinit(rt.gpa);
                    rt.lsp_hover = null;
                    const caret = ed.sels.items[ed.primary].head;
                    // an answer about text or a caret that are no longer there is dropped, and nothing said
                    if (ed.changeSeq() == pending.seq and caret == pending.caret) {
                        if (h.text.len == 0) {
                            try rt.setNote("nothing to say here", .{});
                        } else {
                            const copy = try rt.gpa.dupe(u8, h.text);
                            rt.gpa.free(rt.hover_text);
                            rt.hover_text = copy;
                            rt.hover_doc = d.id;
                            rt.hover_caret = pending.caret;
                            rt.hover_seq = pending.seq;
                            rt.redraw = true;
                        }
                    }
                }
            }
        }

        const pending = rt.lsp_definition orelse return;
        if (pending.doc != d.id) return; // left for that document's turn
        if (now - pending.asked > 5 * std.time.ns_per_s) {
            rt.lsp_definition = null;
            return;
        }
        var def = client.session.takeDefinition(pending.id) orelse return;
        defer def.deinit(rt.gpa);
        rt.lsp_definition = null;

        const caret = ed.sels.items[ed.primary].head;
        if (ed.changeSeq() != pending.seq or caret != pending.caret) return; // dropped, and nothing said
        if (def.places.len == 0) return rt.setNote("no definition found", .{});
        const place = def.places[0];
        const path = (try lsp.proto.uriToPath(rt.gpa, place.uri)) orelse
            return rt.setNote("cannot open {s}", .{place.uri});
        defer rt.gpa.free(path);
        const id = (try rt.openFile(path)) orelse return rt.setNote("cannot open {s}", .{path});
        const target = rt.ws.bufferOf(id) orelse return;
        const offset = lspOffset(target.text(), client.session.encoding, place.line, place.col);
        try rt.jumps.append(rt.gpa, .{ .buffer = pending.doc, .offset = pending.caret });
        try rt.ws.run(.{ .move = .{ .to = offset } });
        rt.redraw = true;
    }

    /// `.definition_back`: pops `jumps` until one whose buffer is still open, switches to it and puts the caret at the offset (clamped to the
    /// text). Nothing when there is none.
    fn jumpBack(rt: *Runtime) Error!void {
        while (rt.jumps.pop()) |j| {
            _ = rt.ws.bufferOf(j.buffer) orelse continue; // closed since: nothing to go back to there
            try rt.ws.run(.{ .buffer = .{ .switch_to = j.buffer } });
            const ed = rt.ws.bufferOf(j.buffer) orelse continue;
            try rt.ws.run(.{ .move = .{ .to = @min(j.offset, ed.text().len()) } });
            rt.redraw = true;
            return;
        }
    }

    /// `.auto_complete`: flips `lsp_auto_complete` and sets the note "completion as you type: on" or "... off".
    fn toggleAutoComplete(rt: *Runtime) Error!void {
        rt.lsp_auto_complete = !rt.lsp_auto_complete;
        if (rt.lsp_auto_complete) {
            try rt.setNote("completion as you type: on", .{});
        } else {
            try rt.setNote("completion as you type: off", .{});
        }
    }

    /// After a command, with `lsp_auto_complete` on: when the command was `.insert` of text whose last byte is `.` or a word byte
    /// (`completion.isWordByte`) and the buffer has one caret, asks for completions (as `requestCompletion`, silently when `completionReady` is
    /// false) when the byte is `.` (the trigger character, `triggerKind` 2), or when it ends a word of at least two bytes and the buffer's
    /// completion list is not open already (an open list narrows by itself). Does nothing when `lsp_auto_complete` is off.
    fn autoCompleteAfter(rt: *Runtime, cmd: core.Command) Error!void {
        if (!rt.lsp_auto_complete) return;
        const typed = switch (cmd) {
            .insert => |t| t,
            else => return,
        };
        if (typed.len == 0) return;
        const last = typed[typed.len - 1];
        if (last == '.') return rt.requestCompletion('.'); // the trigger character, even after other text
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
        try rt.requestCompletion(null);
    }

    // ---- debugging ----

    /// What the debugger is doing, for the snapshot: `off` without a session, `starting` until the program runs, `running`, `stopped`; and
    /// its last words (`dap_message`), which stay after a session ended.
    fn debugStatus(rt: *const Runtime) @import("snapshot.zig").Debug {
        const state: core.DebugState = if (rt.dap_client) |c| switch (c.session.state) {
            .idle, .ended => .off,
            .starting => .starting,
            .running => .running,
            // `stopped` is reported once the stop has been shown (its place arrives a round after the event), so a host never sees a stop
            // without a line; until then the program counts as running
            .stopped => if (c.session.location != null and c.session.stops == rt.dap_stops) .stopped else .running,
        } else .off;
        return .{ .state = state, .message = rt.dap_message };
    }

    /// Whether a debug command would do something now: a breakpoint can be toggled in any buffer; start needs debugging enabled and no
    /// session; continue and the steps need a session stopped; stop needs a session.
    fn debugAvailable(rt: *const Runtime, cmd: core.Command) bool {
        return switch (cmd) {
            .debug_breakpoint => true,
            .debug_start => rt.dap_enabled and rt.dap_client == null,
            .debug_continue, .debug_next, .debug_step_in, .debug_step_out => if (rt.dap_client) |c| c.session.state == .stopped else false,
            .debug_stop => rt.dap_client != null,
            else => false,
        };
    }

    /// The debug commands.
    /// - `debug_breakpoint`: toggles a breakpoint on the current buffer's caret line (`Buffer.toggleBreakpoint`); with a session, the
    ///   adapter is told the file's breakpoints now (`syncBreakpoints`).
    /// - `debug_start`: needs `dap_enabled` and no session. Reads `.fugon/launch.json` under the root (`dap.launch.parse`); a missing or bad
    ///   file, an adapter that is not installed, or debugging off, leaves a message and no session. Otherwise starts the adapter
    ///   (`dap_command`, in the root), gives it every open buffer's breakpoints, and begins the session with the launch.
    /// - `debug_continue`, `debug_next`, `debug_step_in`, `debug_step_out`: when the session is stopped, the breakpoints of every buffer
    ///   are synchronised first (lines move with edits), then the session's `resumeRun`, `stepOver`, `stepIn`, `stepOut`; otherwise
    ///   the message is "not stopped".
    /// - `debug_stop`: ends the session (`Session.terminate`), frees the client, clears the execution mark, says "stopped debugging".
    /// Every message goes to `dap_message` (`setDebugMessage`), and `redraw` is set when state or message changes.
    fn runDebug(rt: *Runtime, cmd: core.Command) Error!void {
        switch (cmd) {
            .debug_breakpoint => {
                _ = try rt.ws.current().toggleBreakpoint();
                try rt.syncBreakpoints(rt.ws.currentId());
                rt.redraw = true;
            },
            .debug_start => {
                if (!rt.dap_enabled) return rt.setDebugMessage("debugging is off", .{});
                if (rt.dap_client != null) return rt.setDebugMessage("already debugging", .{});

                const path = try rt.resolve(".fugon/launch.json");
                defer rt.gpa.free(path);
                const r = rt.read(path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.NotFound => return rt.setDebugMessage("no .fugon/launch.json", .{}),
                    else => return rt.setDebugMessage("bad .fugon/launch.json", .{}),
                };
                defer rt.gpa.free(r.bytes);
                var launch = dap.launch.parse(rt.gpa, r.bytes, rt.root) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return rt.setDebugMessage("bad .fugon/launch.json", .{}),
                };
                defer launch.deinit();

                const client = dap.Client.start(rt.gpa, rt.io, rt.dap_command, rt.root, null) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => {
                        const argv0 = if (rt.dap_command.len > 0) rt.dap_command[0] else "";
                        return rt.setDebugMessage("debug adapter not found: {s}", .{argv0});
                    },
                };
                errdefer client.deinit();

                rt.dap_synced.clearRetainingCapacity();
                const infos = try rt.ws.buffers(rt.gpa);
                defer rt.gpa.free(infos);
                for (infos) |info| {
                    const p = info.path orelse continue;
                    const ed = rt.ws.bufferOf(info.id) orelse continue;
                    const lines = try ed.breakpointLines(rt.gpa);
                    defer rt.gpa.free(lines);
                    if (lines.len == 0) continue;
                    try client.session.setBreakpoints(p, lines);
                    try rt.dap_synced.append(rt.gpa, info.id);
                }
                try client.session.begin(.{ .program = launch.program, .args = launch.args, .cwd = launch.cwd });

                try rt.setDebugMessage("starting debugger", .{});
                rt.dap_client = client;
                rt.dap_stops = 0;
                client.push();
            },
            .debug_continue, .debug_next, .debug_step_in, .debug_step_out => {
                const c = rt.dap_client orelse return rt.setDebugMessage("not stopped", .{});
                if (c.session.state != .stopped) return rt.setDebugMessage("not stopped", .{});
                try rt.syncAllBreakpoints();
                const moved = switch (cmd) {
                    .debug_continue => try c.session.resumeRun(),
                    .debug_next => try c.session.stepOver(),
                    .debug_step_in => try c.session.stepIn(),
                    .debug_step_out => try c.session.stepOut(),
                    else => unreachable,
                };
                if (!moved) return rt.setDebugMessage("not stopped", .{});
                c.push();
                rt.redraw = true;
            },
            .debug_stop => {
                const c = rt.dap_client orelse return rt.setDebugMessage("not debugging", .{});
                try c.session.terminate();
                rt.dap_client = null;
                rt.dap_stops = 0;
                c.deinit();
                rt.dap_synced.clearRetainingCapacity();
                rt.clearExecution();
                try rt.setDebugMessage("stopped debugging", .{});
            },
            else => {},
        }
    }

    /// Tells the adapter the breakpoints of one buffer (lines are 1-based) when it has a path, or an empty list for a buffer that had some
    /// and has none now. Does nothing without a session. Absolute paths: that is what the adapter gets.
    fn syncBreakpoints(rt: *Runtime, id: core.BufferId) Error!void {
        const c = rt.dap_client orelse return;
        const ed = rt.ws.bufferOf(id) orelse return;
        const lines = try ed.breakpointLines(rt.gpa);
        defer rt.gpa.free(lines);
        const was = rt.dapSyncedIndex(id) != null;
        const path = rt.ws.pathOf(id) orelse {
            if (was) _ = rt.dap_synced.orderedRemove(rt.dapSyncedIndex(id).?);
            return;
        };
        if (lines.len > 0) {
            try c.session.setBreakpoints(path, lines);
            if (!was) try rt.dap_synced.append(rt.gpa, id);
        } else if (was) {
            try c.session.setBreakpoints(path, lines);
            _ = rt.dap_synced.orderedRemove(rt.dapSyncedIndex(id).?);
        }
    }

    /// Tells the adapter every open buffer's breakpoints as they are now (lines move with edits).
    fn syncAllBreakpoints(rt: *Runtime) Error!void {
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) try rt.syncBreakpoints(rt.ws.idAt(i));
    }

    fn dapSyncedIndex(rt: *const Runtime, id: core.BufferId) ?usize {
        for (rt.dap_synced.items, 0..) |synced, i| {
            if (synced == id) return i;
        }
        return null;
    }

    /// Removes the execution mark, if there is one.
    fn clearExecution(rt: *Runtime) void {
        const id = rt.dap_exec orelse return;
        if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(null) catch {};
        rt.dap_exec = null;
        rt.redraw = true;
    }

    /// Shows a stop: opens the file when the frame has one that exists, marks the line, puts the caret there, and says where it is.
    fn showStop(rt: *Runtime, loc: dap.Location, reason: []const u8) Error!void {
        const exists = if (rt.statOf(loc.path)) |_| true else |_| false;
        if (loc.path.len > 0 and exists) {
            if (try rt.openFile(loc.path)) |id| {
                rt.clearExecution();
                if (rt.ws.bufferOf(id)) |ed| ed.setExecutionLine(loc.line) catch {};
                rt.dap_exec = id;
                if (loc.line > 0) {
                    try rt.ws.run(.{ .move = .{ .to_line_cell = .{ .line = loc.line - 1, .cell = 0 } } });
                }
                return rt.setDebugMessage("stopped at {s} in {s} ({s}:{d})", .{ reason, loc.name, std.fs.path.basename(loc.path), loc.line });
            }
        }
        try rt.setDebugMessage("stopped at {s} in {s}", .{ reason, loc.name });
    }

    /// One round with the adapter, from `poll`: `Client.update`; a new stop (the session's `stops` counter) opens the stop's file (when it
    /// has one that exists), moves its caret to the line (the view follows) and puts the execution mark there, removing it from where it
    /// was; the session running again removes the mark; the session ending (`ended`, or the adapter gone) removes it, says how
    /// (`exited with code N`, the failure message, or `debug adapter exited`), frees the client and returns to `off`. Without a session it
    /// does nothing.
    fn serviceDap(rt: *Runtime) Error!void {
        const c = rt.dap_client orelse return; // nothing to do without a session
        c.update();

        if (c.gone or c.session.state == .ended) {
            rt.clearExecution();
            if (c.session.exit_code) |code| {
                try rt.setDebugMessage("exited with code {d}", .{code});
            } else if (c.session.failure.len > 0) {
                try rt.setDebugMessage("{s}", .{c.session.failure});
            } else {
                try rt.setDebugMessage("debug adapter exited", .{});
            }
            rt.dap_client = null;
            rt.dap_stops = 0;
            c.deinit();
            rt.dap_synced.clearRetainingCapacity();
            rt.redraw = true;
            return;
        }

        if (c.session.state == .running) rt.clearExecution();

        if (c.session.stops != rt.dap_stops) {
            if (c.session.location) |loc| {
                try rt.showStop(loc, c.session.reason);
            } else {
                try rt.setDebugMessage("stopped at {s}", .{c.session.reason});
            }
            rt.dap_stops = c.session.stops;
            rt.redraw = true;
        }
    }

    fn setDebugMessage(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error!void {
        const message = try std.fmt.allocPrint(rt.gpa, fmt, args);
        rt.gpa.free(rt.dap_message);
        rt.dap_message = message;
        rt.redraw = true;
    }

    // ---- watching ----

    /// Looks at the open files, at most every `poll_interval_ms`. Cheap to call every frame.
    pub fn poll(rt: *Runtime) Error!void {
        if (rt.syntax_busy) try rt.serviceSyntax(); // a parse in slices goes on at every call, not once per interval
        try rt.serviceDap(); // the adapter, if there is one
        try rt.serviceLsp(); // servers are listened to at every call: one poll of a pipe when there is nothing
        const now = std.Io.Timestamp.now(rt.io, .awake);
        if (rt.last_poll) |last| {
            const elapsed_ms = @divTrunc(last.durationTo(now).nanoseconds, std.time.ns_per_ms);
            if (elapsed_ms < rt.poll_interval_ms) return;
        }
        rt.last_poll = now;
        try rt.check();
    }

    /// Whether a service has work it left for later (a parse that did not finish in its slice): a host calls `poll` again
    /// soon rather than waiting for its next tick.
    pub fn busy(rt: *const Runtime) bool {
        return rt.syntax_busy;
    }

    /// Whether something changed that a host should draw (colours arrived) since the last call. Clears it.
    pub fn takeRedraw(rt: *Runtime) bool {
        defer rt.redraw = false;
        return rt.redraw;
    }

    /// Looks at the open files now.
    pub fn check(rt: *Runtime) Error!void {
        const infos = try rt.ws.buffers(rt.gpa);
        defer rt.gpa.free(infos);
        for (infos) |info| {
            const path = info.path orelse continue;
            if (info.conflict) continue; // already told; a host resolves it with save_overwrite, reload or revert
            const known = rt.ws.diskOf(info.id);
            if (!rt.changedOnDisk(path, known)) continue;
            const dirty = (rt.ws.bufferOf(info.id) orelse continue).isDirty();
            const gone = if (rt.statOf(path)) |_| false else |_| true;
            if (gone) {
                // nothing on disk to overwrite, so not a conflict: a save writes the file again
                rt.ws.setDisk(info.id, null);
                try rt.push(.{ .deleted = info.id });
            } else if (dirty) {
                rt.ws.setConflict(info.id, true);
                try rt.push(.{ .conflict = info.id });
            } else {
                try rt.reloadInto(.reload, info.id, path);
            }
        }
        try rt.serviceSyntax(); // a file reloaded from disk is new text
    }

    /// Whether the file is not as it was when `known` was taken. A file that did not exist (null) and still does not is
    /// unchanged; so is a file that is gone when it was already known to be gone.
    fn changedOnDisk(rt: *const Runtime, path: []const u8, known: ?Disk) bool {
        const now = rt.statOf(path) catch return known != null;
        const k = known orelse return true;
        return k.mtime_ns != now.mtime_ns or k.size != now.size;
    }

    // ---- directories ----

    /// The most files `projectFiles` lists.
    pub const project_files_max = 20_000;

    /// Every file under the root, as paths relative to it with `/` separators, sorted by path, for a quick-open list. Directories that start
    /// with a dot and the usual build and dependency folders (`zig-out`, `zig-pkg`, `node_modules`, `target`) are not entered; links are not
    /// followed; at most `project_files_max` are listed. A directory that cannot be read is skipped. Free the list with `freeFiles`.
    pub fn projectFiles(rt: *Runtime, gpa: std.mem.Allocator) Error![][]u8 {
        var files: std.ArrayList([]u8) = .empty;
        errdefer {
            for (files.items) |f| gpa.free(f);
            files.deinit(gpa);
        }
        // The directories still to walk, as paths relative to the root ("" is the root itself).
        var stack: std.ArrayList([]u8) = .empty;
        defer {
            for (stack.items) |d| gpa.free(d);
            stack.deinit(gpa);
        }
        try stack.append(gpa, try gpa.dupe(u8, ""));
        while (files.items.len < project_files_max) {
            const rel = stack.pop() orelse break;
            defer gpa.free(rel);
            const abs = if (rel.len == 0) try gpa.dupe(u8, rt.root) else try std.fs.path.join(gpa, &.{ rt.root, rel });
            defer gpa.free(abs);
            // A directory that cannot be read is skipped: this is not something the user did.
            var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{ .iterate = true }) catch continue;
            defer dir.close(rt.io);
            var it = dir.iterate();
            while (files.items.len < project_files_max) {
                // One unreadable entry ends the listing of this directory; the rest still walk.
                const entry = (it.next(rt.io) catch break) orelse break;
                switch (entry.kind) {
                    .file => {
                        const path = if (rel.len == 0)
                            try gpa.dupe(u8, entry.name)
                        else
                            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
                        errdefer gpa.free(path);
                        try files.append(gpa, path);
                    },
                    .directory => {
                        if (skipProjectDir(entry.name)) continue;
                        const path = if (rel.len == 0)
                            try gpa.dupe(u8, entry.name)
                        else
                            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ rel, entry.name });
                        errdefer gpa.free(path);
                        try stack.append(gpa, path);
                    },
                    // Links are not followed, and neither are sockets, pipes and the like.
                    else => {},
                }
            }
        }
        std.mem.sort([]u8, files.items, {}, lessThanPath);
        return try files.toOwnedSlice(gpa);
    }

    /// Whether a directory of this name under the root is left out of the project's files: hidden ones and the usual
    /// build and dependency folders.
    fn skipProjectDir(name: []const u8) bool {
        if (name.len == 0 or name[0] == '.') return true;
        for ([_][]const u8{ "zig-out", "zig-pkg", "node_modules", "target" }) |skip| {
            if (std.mem.eql(u8, name, skip)) return true;
        }
        return false;
    }

    fn lessThanPath(_: void, a: []u8, b: []u8) bool {
        return std.mem.lessThan(u8, a, b);
    }

    pub fn freeFiles(gpa: std.mem.Allocator, files: [][]u8) void {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }

    /// The entries of a directory (relative to the root, or absolute; "" is the root), directories first, then by name.
    /// For a file picker or a tree. Hidden files are included: hiding them is the host's choice. Free it with
    /// `freeListing`. Null if the directory could not be read (an `Event.failed` says why).
    pub fn listDir(rt: *Runtime, path: []const u8) Error!?[]DirEntry {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{ .iterate = true }) catch |err| {
            try rt.fail(.list, mapOpenError(err), null);
            return null;
        };
        defer dir.close(rt.io);

        var out: std.ArrayList(DirEntry) = .empty;
        errdefer {
            for (out.items) |e| rt.gpa.free(e.name);
            out.deinit(rt.gpa);
        }
        var it = dir.iterate();
        while (true) {
            const entry = (it.next(rt.io) catch |err| {
                for (out.items) |e| rt.gpa.free(e.name);
                out.deinit(rt.gpa);
                try rt.fail(.list, mapOpenError(err), null);
                return null;
            }) orelse break;
            const name = try rt.gpa.dupe(u8, entry.name);
            errdefer rt.gpa.free(name);
            try out.append(rt.gpa, .{ .name = name, .kind = switch (entry.kind) {
                .directory => .directory,
                .file => .file,
                else => .other,
            } });
        }
        std.mem.sort(DirEntry, out.items, {}, lessThan);
        return try out.toOwnedSlice(rt.gpa);
    }

    pub fn freeListing(gpa: std.mem.Allocator, entries: []DirEntry) void {
        for (entries) |e| gpa.free(e.name);
        gpa.free(entries);
    }

    fn lessThan(_: void, a: DirEntry, b: DirEntry) bool {
        const a_dir = a.kind == .directory;
        const b_dir = b.kind == .directory;
        if (a_dir != b_dir) return a_dir;
        return std.mem.lessThan(u8, a.name, b.name);
    }

    // ---- events ----

    /// What happened since the last `clearEvents`. Valid until the next command or poll.
    pub fn events(rt: *const Runtime) []const Event {
        return rt.pending.items;
    }

    pub fn clearEvents(rt: *Runtime) void {
        rt.pending.clearRetainingCapacity();
    }

    fn push(rt: *Runtime, e: Event) Error!void {
        try rt.pending.append(rt.gpa, e);
    }

    fn failReason(rt: *Runtime, op: Event.Op, reason: Event.Reason, id: ?core.BufferId) Error!void {
        try rt.push(.{ .failed = .{ .op = op, .reason = reason, .id = id } });
    }

    fn fail(rt: *Runtime, op: Event.Op, err: IoError, id: ?core.BufferId) Error!void {
        const reason: Event.Reason = switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => .not_found,
            error.AccessDenied => .access_denied,
            error.IsDirectory => .is_directory,
            error.NotDirectory => .not_a_directory,
            error.TooBig => .too_big,
            error.NotUtf8 => .not_utf8,
            error.Io => .io,
        };
        try rt.failReason(op, reason, id);
    }

    // ---- paths and files ----

    /// An absolute, normalized path for `path` (absolute, or relative to the root). The caller frees it.
    pub fn resolve(rt: *const Runtime, path: []const u8) ![]u8 {
        return std.fs.path.resolveAlloc(rt.gpa, &.{ rt.root, path });
    }

    /// The name a buffer shows: the path relative to the root when it is inside it, else the whole path.
    pub fn nameFor(rt: *const Runtime, abs: []const u8) []const u8 {
        if (abs.len > rt.root.len and std.mem.startsWith(u8, abs, rt.root) and std.fs.path.isSep(abs[rt.root.len])) {
            return abs[rt.root.len + 1 ..];
        }
        return abs;
    }

    const IoError = error{ OutOfMemory, NotFound, AccessDenied, IsDirectory, NotDirectory, TooBig, NotUtf8, Io };

    fn statOf(rt: *const Runtime, abs: []const u8) IoError!Disk {
        const st = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch |err| return mapOpenError(err);
        if (st.kind == .directory) return error.IsDirectory;
        return .{ .mtime_ns = st.mtime.nanoseconds, .size = st.size };
    }

    /// The file's bytes (the caller frees them), checked to be text, and what it looked like. The stat is taken before
    /// the read, so a write in between shows up as a change on the next poll instead of being missed.
    fn read(rt: *const Runtime, abs: []const u8) IoError!struct { bytes: []u8, disk: Disk } {
        const disk = try rt.statOf(abs);
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, abs, rt.gpa, .limited(max_file_size)) catch |err| {
            return mapOpenError(err);
        };
        errdefer rt.gpa.free(bytes);
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.NotUtf8;
        return .{ .bytes = bytes, .disk = disk };
    }
};

fn mapOpenError(err: anyerror) Runtime.IoError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound => error.NotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.IsDir => error.IsDirectory,
        error.NotDir => error.NotDirectory,
        error.StreamTooLong, error.FileTooBig => error.TooBig,
        else => error.Io,
    };
}

fn mapWriteError(err: anyerror) Runtime.IoError {
    return mapOpenError(err);
}

/// An absolute, normalized form of `path`, resolved against the process's working directory when it is relative.
fn absolute(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolveAlloc(gpa, &.{path});
    const cwd = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(cwd);
    return std.fs.path.resolveAlloc(gpa, &.{ cwd, path });
}

// ---- tests ----

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    rt: Runtime,
    root: [:0]u8,

    fn init(fx: *Fixture) !void {
        fx.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        fx.root = try fx.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fx.root);
        fx.rt = try Runtime.init(testing.allocator, testing.io, fx.root, "scratch", "");
    }

    fn deinit(fx: *Fixture) void {
        fx.rt.deinit();
        testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    fn put(fx: *Fixture, name: []const u8, data: []const u8) !void {
        try fx.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn get(fx: *Fixture, name: []const u8) ![]u8 {
        return fx.tmp.dir.readFileAlloc(testing.io, name, testing.allocator, .limited(1 << 20));
    }

    fn expectText(fx: *Fixture, want: []const u8) !void {
        try core.expectText(fx.rt.ws.current().text(), want);
    }

    fn type_(fx: *Fixture, s: []const u8) !void {
        try fx.rt.run(.{ .insert = s });
    }

    /// The last event, and clears them all.
    fn last(fx: *Fixture) ?Event {
        defer fx.rt.clearEvents();
        const ev = fx.rt.events();
        return if (ev.len == 0) null else ev[ev.len - 1];
    }

    fn lastFailure(fx: *Fixture) ?Event.Reason {
        const e = fx.last() orelse return null;
        return switch (e) {
            .failed => |f| f.reason,
            else => null,
        };
    }
};

test "opening a file replaces the untouched scratch buffer, and names the buffer relative to the root" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "hello");

    const id = (try fx.rt.open("a.txt")).?;
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
    try testing.expectEqual(id, fx.rt.ws.currentId());
    try testing.expectEqualStrings("a.txt", fx.rt.ws.currentName());
    try fx.expectText("hello");
    try testing.expect(!fx.rt.ws.current().isDirty());

    // opening it again switches to it instead of opening a second buffer
    _ = try fx.rt.open("./a.txt");
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
}

test "a second file gets its own buffer; the same path in another spelling finds the first" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "A");
    try fx.put("b.txt", "B");
    const a = (try fx.rt.open("a.txt")).?;
    const b = (try fx.rt.open("b.txt")).?;
    try testing.expect(a != b);
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.count());
    try testing.expectEqual(a, (try fx.rt.open("x/../a.txt")).?);
    try testing.expectEqual(a, fx.rt.ws.currentId());
}

test "a path that does not exist opens an empty buffer that creates the file on save" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    _ = try fx.rt.open("new.txt");
    try fx.expectText("");
    try fx.type_("fresh");
    try fx.rt.run(.{ .file = .save });
    const got = try fx.get("new.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("fresh", got);
    try testing.expect(!fx.rt.ws.current().isDirty());
    try testing.expect(fx.last().? == .saved);
}

test "binary files, directories and too-big files are refused with a reason, and change nothing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("bin", "ok\xff\xfe");
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("bin"));
    try testing.expectEqual(Event.Reason.not_utf8, fx.lastFailure().?);
    try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("sub"));
    try testing.expectEqual(Event.Reason.is_directory, fx.lastFailure().?);
    try testing.expectEqual(@as(usize, 1), fx.rt.ws.count());
    try testing.expect(fx.rt.ws.isPristineScratch());
}

test "save refuses when the file changed on disk, save_overwrite does not" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    _ = try fx.rt.open("a.txt");
    try fx.type_("mine ");
    try fx.put("a.txt", "someone else's longer text");

    try fx.rt.run(.{ .file = .save });
    try testing.expectEqual(Event.Reason.changed_on_disk, fx.lastFailure().?);
    try testing.expect(fx.rt.ws.conflictOf(fx.rt.ws.currentId()));
    try testing.expect(fx.rt.ws.current().isDirty());
    {
        const got = try fx.get("a.txt");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("someone else's longer text", got);
    }

    try testing.expect(fx.rt.available(.{ .file = .save_overwrite }));
    try fx.rt.run(.{ .file = .save_overwrite });
    {
        const got = try fx.get("a.txt");
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("mine one", got);
    }
    try testing.expect(!fx.rt.ws.conflictOf(fx.rt.ws.currentId()));
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "polling reloads a clean buffer whose file changed, and marks a dirty one in conflict" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    try fx.put("b.txt", "two");
    const a = (try fx.rt.open("a.txt")).?;
    const b = (try fx.rt.open("b.txt")).?;
    try fx.type_("edit "); // b is dirty
    fx.rt.clearEvents();

    try fx.put("a.txt", "one, changed");
    try fx.put("b.txt", "two, changed");
    try fx.rt.check();

    const ev = fx.rt.events();
    try testing.expectEqual(@as(usize, 2), ev.len);
    try testing.expectEqual(a, ev[0].reloaded);
    try testing.expectEqual(b, ev[1].conflict);
    try fx.expectText("edit two"); // b untouched
    try core.expectText(fx.rt.ws.bufferOf(a).?.text(), "one, changed");
    try testing.expect(fx.rt.ws.conflictOf(b));

    // told once, not on every poll
    fx.rt.clearEvents();
    try fx.rt.check();
    try testing.expectEqual(@as(usize, 0), fx.rt.events().len);
}

test "a file that disappears is reported; a dirty buffer keeps its text and can save it back" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    const a = (try fx.rt.open("a.txt")).?;
    try fx.type_("x");
    fx.rt.clearEvents();

    try fx.tmp.dir.deleteFile(testing.io, "a.txt");
    try fx.rt.check();
    try testing.expectEqual(a, fx.last().?.deleted);
    try fx.rt.check();
    try testing.expectEqual(@as(?Event, null), fx.last()); // not again

    try fx.rt.run(.{ .file = .save });
    const got = try fx.get("a.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("xone", got);
}

test "reload keeps unsaved changes; revert throws them away" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one");
    _ = try fx.rt.open("a.txt");
    try fx.type_("x");
    try testing.expect(!fx.rt.available(.{ .file = .reload }));
    try fx.rt.run(.{ .file = .reload });
    try testing.expectEqual(Event.Reason.unsaved_changes, fx.lastFailure().?);
    try fx.expectText("xone");
    try fx.rt.run(.{ .file = .revert });
    try fx.expectText("one");
    try testing.expect(!fx.rt.ws.current().isDirty());
}

test "save_as names the buffer and refuses an existing file; a buffer with no file cannot save" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("taken.txt", "x");
    try fx.type_("text");
    try testing.expect(!fx.rt.available(.{ .file = .save }));
    try fx.rt.run(.{ .file = .save });
    try testing.expectEqual(Event.Reason.no_path, fx.lastFailure().?);

    try fx.rt.run(.{ .file = .{ .save_as = "taken.txt" } });
    try testing.expectEqual(Event.Reason.exists, fx.lastFailure().?);
    try fx.rt.run(.{ .file = .{ .save_as = "sub.txt" } });
    try testing.expectEqualStrings("sub.txt", fx.rt.ws.currentName());
    try testing.expect(fx.rt.ws.pathOf(fx.rt.ws.currentId()) != null);
    const got = try fx.get("sub.txt");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("text", got);
}

test "listDir puts directories first, then sorts by name" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("b.txt", "");
    try fx.put("a.txt", "");
    try fx.tmp.dir.createDir(testing.io, "zdir", .default_dir);
    const list = (try fx.rt.listDir("")).?;
    defer Runtime.freeListing(testing.allocator, list);
    try testing.expectEqual(@as(usize, 3), list.len);
    try testing.expectEqualStrings("zdir", list[0].name);
    try testing.expectEqual(DirEntry.Kind.directory, list[0].kind);
    try testing.expectEqualStrings("a.txt", list[1].name);
    try testing.expectEqualStrings("b.txt", list[2].name);

    try testing.expectEqual(@as(?[]DirEntry, null), try fx.rt.listDir("nope"));
    try testing.expectEqual(Event.Reason.not_found, fx.lastFailure().?);
}

test "set_root renames the open buffers and resolves later paths against the new root" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.tmp.dir.createDir(testing.io, "sub", .default_dir);
    try fx.put("sub/c.txt", "C");
    _ = try fx.rt.open("sub/c.txt");
    try testing.expectEqualStrings("sub/c.txt", fx.rt.ws.currentName());
    try fx.rt.run(.{ .file = .{ .set_root = "sub" } });
    try testing.expectEqualStrings("c.txt", fx.rt.ws.currentName());
    try fx.rt.run(.{ .file = .{ .set_root = "missing" } });
    try testing.expectEqual(Event.Reason.not_found, fx.lastFailure().?);
    try testing.expectEqualStrings("c.txt", fx.rt.ws.currentName());
}

test "commands that are not file commands go to the workspace" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .buffer = .new });
    try testing.expectEqual(@as(usize, 2), fx.rt.ws.count());
    try testing.expect(fx.rt.available(.{ .buffer = .next }));
}

fn classAt(row: core.Row, start: usize) ?core.SyntaxClass {
    for (row.decorations) |d| {
        if (d.kind == .syntax and d.start == start) return d.class;
    }
    return null;
}

test "a file with a language is coloured by tree-sitter, and the colours follow the typing" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.zig", "const x = 42; // hi\n");
    _ = try fx.rt.open("a.zig");
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0)); // const
    try testing.expectEqual(@as(?core.SyntaxClass, .number), classAt(snap.rows()[0], 10)); // 42
    try testing.expectEqual(@as(?core.SyntaxClass, .comment), classAt(snap.rows()[0], 14)); // // hi

    // type "pub " at the start: everything moves over, and the new keyword is found
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "pub " });
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0)); // pub
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 4)); // const
    try testing.expectEqual(@as(?core.SyntaxClass, .number), classAt(snap.rows()[0], 14)); // 42
    try fx.rt.run(.undo);
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0));
    try testing.expectEqual(@as(?core.SyntaxClass, .number), classAt(snap.rows()[0], 10));
}

test "a file with no language, or saved under a name that has none, has no colours" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("notes.txt", "const x = 42;\n");
    _ = try fx.rt.open("notes.txt");
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, null), classAt(snap.rows()[0], 0));

    try fx.rt.run(.{ .file = .{ .save_as = "now.zig" } }); // a language by its new name
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0));
    try fx.rt.run(.{ .file = .{ .open = "notes.txt" } });
    try fx.rt.run(.{ .file = .{ .save_as = "plain.dat" } });
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, null), classAt(snap.rows()[0], 0));
}

test "a big file is coloured over several calls, and a reload from disk is parsed again" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(testing.allocator);
    for (0..30000) |i| try big.print(testing.allocator, "pub fn f{d}(a: u32) u32 {{ return a + {d}; }}\n", .{ i, i });
    try fx.put("big.zig", big.items);
    _ = try fx.rt.open("big.zig");
    var calls: usize = 0;
    while (fx.rt.busy()) : (calls += 1) {
        try fx.rt.poll();
        try testing.expect(calls < 10_000);
    }
    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0)); // pub
    try testing.expect(fx.rt.takeRedraw()); // the colours arrived: a host with nothing else to do still draws

    // changed on disk, buffer clean: it is read again and coloured again
    try fx.put("big.zig", "const changed = 1;\n");
    try fx.rt.check();
    while (fx.rt.busy()) try fx.rt.poll();
    _ = try fx.rt.snapshot(&snap, 3, 0);
    try testing.expectEqualStrings("const changed = 1;", snap.rows()[0].text);
    try testing.expectEqual(@as(?core.SyntaxClass, .keyword), classAt(snap.rows()[0], 0));
    try testing.expectEqual(@as(?core.SyntaxClass, .number), classAt(snap.rows()[0], 16));
}

// ---- language servers (against a fake one that publishes where the text says ERROR or WARN) ----

fn pollUntil(fx: *Fixture, comptime what: []const u8, check: *const fn (*Fixture) bool) !void {
    var tries: usize = 0;
    while (!check(fx)) : (tries += 1) {
        if (tries > 600) {
            std.debug.print("gave up waiting for {s}\n", .{what});
        }
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

fn hasDiagnostic(fx: *Fixture) bool {
    const ed = fx.rt.ws.current();
    return ed.decos.get(.diagnostics).items.len > 0;
}

fn noDiagnostic(fx: *Fixture) bool {
    return !hasDiagnostic(fx);
}

var fake_path_buf: [std.fs.max_path_bytes]u8 = undefined;

/// The fake server's path, absolute: it is started in the project's directory, where a relative one would not be found.
fn fakePath() []const u8 {
    const opts = @import("test_options");
    const n = std.Io.Dir.cwd().realPathFile(testing.io, opts.fake_lsp, &fake_path_buf) catch @panic("the fake language server is not built");
    return fake_path_buf[0..n];
}

var fake_argv: [2][]const u8 = undefined;

fn fakeServer(fx: *Fixture, extra: []const []const u8) void {
    fake_argv[0] = fakePath();
    if (extra.len > 0) fake_argv[1] = extra[0];
    fx.rt.lsp_enabled = true;
    fx.rt.lsp_commands.set(.zig, fake_argv[0 .. 1 + extra.len]);
}

test "a language server's diagnostics become decorations, follow typing, and are told in words under the caret" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fakeServer(&fx, &.{});
    try fx.put("a.zig", "const x = 1;\nconst y = ERROR;\n");
    _ = try fx.rt.open("a.zig");
    try pollUntil(&fx, "the first diagnostics", hasDiagnostic);

    var snap = core.Snapshot.init(testing.allocator);
    defer snap.deinit();
    _ = try fx.rt.snapshot(&snap, 4, 0);
    var found: ?core.Decoration = null;
    for (snap.rows()[1].decorations) |d| {
        if (d.kind == .diagnostic_error) found = d;
    }
    try testing.expectEqual(@as(usize, 10), found.?.start); // ERROR, on the second line
    try testing.expectEqual(@as(usize, 15), found.?.end);

    // the caret on it: the message is in the snapshot; off it, not
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 12 } } });
    _ = try fx.rt.snapshot(&snap, 4, 0);
    try testing.expectEqual(@as(?core.DecorationKind, .diagnostic_error), snap.diagnostic_kind);
    try testing.expectEqualStrings("fake error: found ERROR", snap.diagnostic_message);
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 0, .cell = 2 } } });
    _ = try fx.rt.snapshot(&snap, 4, 0);
    try testing.expectEqual(@as(?core.DecorationKind, null), snap.diagnostic_kind);

    // typing before it moves it at once; the server's word for the new text comes after the pause
    try fx.rt.run(.{ .move = .{ .to = 0 } });
    try fx.rt.run(.{ .insert = "// " });
    _ = try fx.rt.snapshot(&snap, 4, 0);
    found = null;
    for (snap.rows()[0].decorations) |d| {
        if (d.kind == .diagnostic_error) found = d;
    }
    try testing.expect(found == null); // the first line has none
    found = null;
    for (snap.rows()[1].decorations) |d| {
        if (d.kind == .diagnostic_error) found = d;
    }
    try testing.expectEqual(@as(usize, 10), found.?.start); // the second line did not move: the insert was on the first

    // taking ERROR out of the text clears the diagnostics once the server has heard
    try fx.rt.run(.{ .move = .{ .to_line_cell = .{ .line = 1, .cell = 15 } } });
    for (0..5) |_| try fx.rt.run(.delete_back);
    try pollUntil(&fx, "the diagnostics to clear", noDiagnostic);
}

test "positions in UTF-16, which a server that does not know UTF-8 uses, are converted" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fakeServer(&fx, &.{"--utf16"});
    try fx.put("a.zig", "// é𝄞 ERROR\n"); // é is two bytes and one unit, 𝄞 four bytes and two units
    _ = try fx.rt.open("a.zig");
    try pollUntil(&fx, "the diagnostics", hasDiagnostic);
    const d = fx.rt.ws.current().decos.get(.diagnostics).items[0];
    try testing.expectEqual(@as(usize, 10), d.start); // in bytes: "// " 3, é 2, 𝄞 4, a space 1; the server said unit 7
    try testing.expectEqual(@as(usize, 15), d.end);
}

test "a server that is not there, or that goes away, leaves the editor working and plain" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fx.rt.lsp_enabled = true;
    fx.rt.lsp_commands.set(.zig, &.{"definitely-not-a-language-server-xyz"});
    try fx.put("a.zig", "const x = ERROR;\n");
    _ = try fx.rt.open("a.zig");
    for (0..20) |_| try fx.rt.poll();
    try testing.expect(noDiagnostic(&fx));
    try fx.rt.run(.{ .insert = "x" }); // still editable
    try fx.rt.run(.{ .file = .save });

    // one that starts and leaves at once (`true` ends without a word)
    var fx2: Fixture = undefined;
    try fx2.init();
    defer fx2.deinit();
    fx2.rt.lsp_enabled = true;
    fx2.rt.lsp_commands.set(.zig, &.{"true"});
    try fx2.put("b.zig", "const x = ERROR;\n");
    _ = try fx2.rt.open("b.zig");
    var tries: usize = 0;
    while (tries < 100) : (tries += 1) {
        try fx2.rt.poll();
        testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try testing.expect(noDiagnostic(&fx2));
}

test "language servers are off unless turned on" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    fake_argv[0] = fakePath();
    fx.rt.lsp_commands.set(.zig, fake_argv[0..1]); // a server is configured, but `lsp_enabled` stays false
    try fx.put("a.zig", "const x = ERROR;\n");
    _ = try fx.rt.open("a.zig");
    for (0..20) |_| {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try testing.expect(noDiagnostic(&fx));
    try testing.expectEqual(@as(usize, 0), fx.rt.lsp_servers.items.len);
}

test "a buffer gets the comment prefix of its file's kind" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.zig", "x\n");
    try fx.put("b.py", "y\n");
    try fx.put("c.txt", "z\n");
    _ = try fx.rt.open("a.zig");
    try fx.rt.run(.toggle_comment);
    try core.expectText(fx.rt.ws.current().text(), "// x\n");
    _ = try fx.rt.open("b.py");
    try fx.rt.run(.toggle_comment);
    try core.expectText(fx.rt.ws.current().text(), "# y\n");
    _ = try fx.rt.open("c.txt");
    try testing.expect(!fx.rt.available(.toggle_comment)); // no known comments: nothing to toggle
    try testing.expectEqualStrings("//", Runtime.commentPrefixFor("dir/main.C"));
}
