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
//!
//! The state and the functions of the services it runs live by concern next to this file: syntax highlighting in
//! `runtime_syntax.zig` (`syn`), language servers, completion and navigation in `runtime_lsp.zig` (`lsp`), and debugging in
//! `runtime_dap.zig` (`dap`). Each function there takes the runtime and is aliased in `Runtime` below, so it is called as
//! `rt.f(...)` here and by the hosts and tests.
const std = @import("std");
const core = @import("root.zig");
const ws_mod = @import("workspace.zig");
const Workspace = ws_mod.Workspace;
const Disk = ws_mod.Disk;
const syntax = @import("syntax");
const lsp = @import("lsp");
const runtime_syntax = @import("runtime_syntax.zig");
const runtime_pairs = @import("runtime_pairs.zig");
const runtime_expand = @import("runtime_expand.zig");
const runtime_indent = @import("runtime_indent.zig");
const runtime_autoclose = @import("runtime_autoclose.zig");
const runtime_tidy = @import("runtime_tidy.zig");
const settings_mod = @import("settings.zig");
const runtime_lsp = @import("runtime_lsp.zig");
const runtime_diagnostics = @import("runtime_diagnostics.zig");
const runtime_recent = @import("runtime_recent.zig");
const runtime_changes = @import("runtime_changes.zig");
const runtime_breakpoints = @import("runtime_breakpoints.zig");
const runtime_dap = @import("runtime_dap.zig");
const runtime_marks = @import("runtime_marks.zig");
const runtime_session = @import("runtime_session.zig");
const runtime_recover = @import("runtime_recover.zig");
const diff_view = @import("diff_view.zig");
const runtime_agent = @import("runtime_agent.zig");
const runtime_search = @import("runtime_search.zig");
const runtime_read = @import("runtime_read.zig");
const runtime_edit = @import("runtime_edit.zig");
const runtime_vcs = @import("runtime_vcs.zig");
const runtime_tree = @import("runtime_tree.zig");
const watcher = @import("watcher.zig");
const atomic_write = @import("atomic_write.zig");
const eol = @import("eol.zig");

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
        /// The file looks binary: a NUL byte in its first `binary_probe` bytes. Text with bytes that are not valid UTF-8 opens (they are kept as they are).
        binary,
        io,
    };
};

/// One code action in the list `Runtime.takeCodeActions` hands over. The strings are owned by the runtime and stay valid until the
/// next `.code_actions`, or a `.code_action` that refuses them as out of date (the list is stale after an action is applied).
pub const CodeActionItem = struct {
    title: []const u8,
    /// `quickfix`, `refactor.extract`, ...; empty when the server gave none.
    kind: []const u8,
    /// The server marks it as the one to take (`isPreferred`).
    preferred: bool,
};

pub const DirEntry = struct {
    /// Owned by the listing: free it with `Runtime.freeListing`.
    name: []u8,
    kind: Kind,
    /// The size in bytes and the time of the last change (seconds since 1970, UTC): null until `Runtime.describeEntries`, and for an
    /// entry that cannot be looked at (a broken link).
    size: ?u64 = null,
    modified: ?i64 = null,

    pub const Kind = enum { directory, file, other };
};

/// How many entries of one listing are looked at for their size and time: each is a call to the file system, made on a keystroke.
pub const described_max: usize = 5000;

/// The most a file can be and still be opened.
pub const max_file_size: usize = 256 * 1024 * 1024;

/// How much of the start of a file is looked at to tell a binary file from text: a NUL byte in it makes the file binary (refused).
pub const binary_probe: usize = 8192;

/// The most the settings file can be. It is a handful of lines; anything larger is not a settings file, and reading it is not worth the memory.
pub const max_settings_size: usize = 64 * 1024;
/// How many theme files are listed, and the biggest read: a theme is a few hundred bytes (the settings' own limit applies to a file this size too).
pub const max_theme_files: usize = 200;
pub const max_theme_bytes: usize = 64 * 1024;

pub const Runtime = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Owned here. Not for hosts: they go through the methods below.
    ws: Workspace,
    /// Absolute, normalized, no trailing separator. Relative paths in commands are relative to it.
    root: []u8,
    pending: std.ArrayList(Event) = .empty,
    /// The syntax highlighting of the buffers whose file has a language: see `runtime_syntax.zig`.
    syn: runtime_syntax.State = .{},
    /// Bracket pairs next to the caret (marks and commands): see `runtime_pairs.zig`.
    pairs: runtime_pairs.State = .{},
    /// Expanding the selection by the syntax tree: see `runtime_expand.zig`.
    expand: runtime_expand.State = .{},
    /// Language servers, completion and navigation: see `runtime_lsp.zig`.
    lsp: runtime_lsp.State = .{},
    /// Debugging: see `runtime_dap.zig`.
    dap: runtime_dap.State = .{},
    /// The agent thread and its process: see `runtime_agent.zig`.
    agent: runtime_agent.State = .{},
    /// Version control: the branch, and the committed text and change marks of the open files. Off unless the host turns it on: see `runtime_vcs.zig`.
    vcs: runtime_vcs.State = .{},
    /// What the files tree reads and the directory watcher is given for it (`runtime_tree.zig`).
    tree: runtime_tree.State = .{},
    /// The user's marks of the project and the file they are kept in: see `runtime_marks.zig`.
    marks: runtime_marks.State = .{},
    /// Copies of unsaved text, kept against a crash. Off until `recoverEnable`: see `runtime_recover.zig`.
    recovery: runtime_recover.State = .{},
    /// The user's settings (`settings.zig`): the defaults until `loadSettings` reads the file. The strings in it live in `settings_arena`.
    settings: settings_mod.Settings = .{},
    settings_arena: ?std.heap.ArenaAllocator = null,
    /// Where the settings file is, as `loadSettings` last found it (owned here; null when the environment names no place, or when no load has run).
    /// `openSettings` opens and creates it there.
    settings_path: ?[]u8 = null,
    /// The recent files and root directories, and the state file they are written to (`runtime_recent.zig`). The lists live in
    /// memory only until `loadSettings` names the place.
    recent: runtime_recent.State = .{},
    /// A word for the host to show once (`takeNote`): "no definition found", "completion as you type on". Owned.
    note: []u8 = &.{},
    note_new: bool = false,
    /// What a service changed (colours arrived), so a host with nothing else to draw still redraws (see `takeRedraw`).
    redraw: bool = false,
    /// How often `poll` looks at the disk where there is no complete watcher (see `watch`).
    poll_interval_ms: u32 = 500,
    last_poll: ?std.Io.Timestamp = null,
    /// Directory watcher (`watcher.zig`): the runtime looks at the disk when it says something changed, not on a timer. Inert where there is no inotify.
    watch: watcher.Watcher = .{},
    /// The signature of the directories the watcher was last given (`watchSignature`), and whether it was given any: a cheap way to notice that an
    /// open file, the root or the repository changed.
    watch_sig: u64 = 0,
    watch_synced: bool = false,
    /// Whether the watcher said something changed since the last `poll`: the disk check and version control both read it.
    watch_changed: bool = false,
    /// When the last command ran (`run`): what `idleWake` reads to tell a user at work from an idle window.
    last_run: ?std.Io.Timestamp = null,

    pub const Error = error{OutOfMemory};

    /// `root` is a directory path, absolute or relative to the process's working directory. It is not touched until
    /// something is opened, so a root that does not exist is only noticed then. The workspace starts with one buffer, named
    /// `name` and holding `contents`; the first file opened replaces it if nothing was typed into it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8, contents: []const u8) !Runtime {
        var ws = try Workspace.init(gpa, name, contents);
        errdefer ws.deinit();
        const abs = try absolute(gpa, io, root);
        errdefer gpa.free(abs);
        // The root the runtime starts with is a recent directory from the start (it is always the first one).
        var recent: runtime_recent.State = .{};
        errdefer recent.deinit(gpa);
        try runtime_recent.rememberDir(&recent, gpa, abs);
        var rt: Runtime = .{ .gpa = gpa, .io = io, .ws = ws, .root = abs, .recent = recent, .watch = watcher.Watcher.init() };
        // A marks file that cannot be read or parsed is no marks, never a failed start; running out of memory here leaves the
        // project with no marks for this session, and the next change writes the file again.
        runtime_marks.load(&rt) catch {};
        return rt;
    }

    pub fn deinit(rt: *Runtime) void {
        if (rt.settings_arena) |*a| a.deinit();
        if (rt.settings_path) |p| rt.gpa.free(p);
        rt.gpa.free(rt.note);
        rt.lsp.deinit(rt.gpa);
        rt.dap.deinit(rt.gpa);
        rt.agent.deinit(rt.gpa);
        rt.vcs.deinit(rt.gpa);
        rt.tree.deinit(rt.gpa);
        rt.marks.deinit(rt.gpa);
        rt.recovery.deinit(rt.gpa, rt.io);
        rt.syn.deinit(rt.gpa);
        rt.expand.deinit(rt.gpa);
        rt.recent.deinit(rt.gpa);
        rt.watch.deinit();
        rt.ws.deinit();
        rt.gpa.free(rt.root);
        rt.pending.deinit(rt.gpa);
    }

    /// Reads the user's settings file (`settings.zig`: where it is is `settings.pathFrom` of `env`) into `rt.settings`. The host calls it at startup, once. No file, no
    /// place for one, or a place no file can be at (a file where a folder should be): the defaults, and null. A file that cannot be read, is not UTF-8 or does not parse:
    /// the defaults and the one-line problem to show the user ("settings.zon:3:5: ..."; owned: the caller frees it with `rt.gpa`). A file is applied whole or not at
    /// all. A second call replaces what the first loaded. The place is kept (`settings_path`) whatever the outcome, for `openSettings`.
    pub fn loadSettings(rt: *Runtime, env: *const std.process.Environ.Map) Error!?[]u8 {
        // The place is remembered whatever happens next: a file that is missing, unreadable or bad is still the file
        // `openSettings` opens, and a second load replaces the first place (and frees it).
        const found = try settings_mod.pathFrom(rt.gpa, env);
        if (rt.settings_path) |old| rt.gpa.free(old);
        rt.settings_path = found;
        // The recent lists are kept next to the settings file, wherever that is (or nowhere): read them before anything
        // that may use them. A state file that is not there is no error.
        try runtime_recent.load(rt);
        try runtime_agent.loadChoice(rt); // the agent and model chosen in an earlier run, unless the environment named them
        const path = found orelse {
            rt.defaultSettings();
            rt.syncBuffers();
            return null;
        };
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, path, rt.gpa, .limited(max_settings_size)) catch |err| switch (mapOpenError(err)) {
            // A missing file, or a place where no file can be (a file where a folder should be): the defaults, and no
            // message at startup. `openSettings` says the second one when the user asks for the file.
            error.NotFound, error.NotDirectory => {
                rt.defaultSettings();
                rt.syncBuffers();
                return null;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => |reason| return try rt.settingsProblem(path, reason),
        };
        defer rt.gpa.free(bytes);
        const out = try settings_mod.parse(rt.gpa, bytes);
        switch (out) {
            .ok => |parsed| {
                rt.defaultSettings(); // free the old arena, whose strings `rt.settings` still points into
                rt.settings_arena = parsed.arena;
                rt.settings = parsed.settings;
                rt.syncBuffers();
                return null;
            },
            .bad => |problem| return problem,
        }
    }

    /// `FileCommand.open_settings`: opens the settings file, creating it (and its folder) from `settings.template` when it is not there. Never overwrites an
    /// existing file. The place is `settings_path`, which `loadSettings` remembered; a host that never loaded settings has none, and the command fails with `no_path`.
    fn openSettings(rt: *Runtime) Error!void {
        const stored = rt.settings_path orelse return rt.failReason(.open, .no_path, null);
        // The place as `loadSettings` read it: it is made absolute against the process's working directory, because
        // `openFile` would resolve a relative path against the root, and the two are not the same folder.
        const path = absolute(rt.gpa, rt.io, stored) catch |err| return rt.fail(.open, mapOpenError(err), null);
        defer rt.gpa.free(path);
        // An existing file (a good one or one with a mistake the user came to fix) is simply opened. The stat is only
        // to tell "not there" from "there": a folder, or no permission, is reported by `openFile`/`read` as for any file.
        if (rt.statOf(path)) |_| {
            _ = try rt.openFile(path);
            return;
        } else |err| switch (err) {
            error.NotFound => {},
            else => return rt.fail(.open, err, null),
        }

        // The folder first, every missing level. A file where a folder should be is an error from here: nothing is opened.
        if (std.fs.path.dirname(path)) |folder| {
            std.Io.Dir.cwd().createDirPath(rt.io, folder) catch |err| return rt.fail(.open, mapOpenError(err), null);
        }

        // Exclusive: a file that appeared since the stat is opened as it is, never overwritten. A failed write removes the
        // file this call made, so a half a template never stays behind.
        var file = std.Io.Dir.cwd().createFile(rt.io, path, .{ .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                _ = try rt.openFile(path);
                return;
            },
            else => |e| return rt.fail(.open, mapOpenError(e), null),
        };
        const written = writeTemplate(rt.io, file);
        file.close(rt.io);
        written catch |err| {
            std.Io.Dir.cwd().deleteFile(rt.io, path) catch {};
            return rt.fail(.open, mapOpenError(err), null);
        };

        _ = try rt.openFile(path);
    }

    /// The settings are the defaults and no file's strings are kept alive any more.
    fn defaultSettings(rt: *Runtime) void {
        rt.settings = .{}; // before the arena goes: nothing in it points into the arena now
        if (rt.settings_arena) |*a| {
            a.deinit();
            rt.settings_arena = null;
        }
    }

    /// The one line for a settings file that could not be read: "settings.zon: cannot read <path>: <reason>".
    fn settingsProblem(rt: *Runtime, path: []const u8, reason: IoError) Error![]u8 {
        const why: []const u8 = switch (reason) {
            error.AccessDenied => "permission denied",
            error.IsDirectory => "it is a folder",
            error.NotDirectory => "a folder on the way is not a folder",
            error.TooBig => "it is too big",
            error.Binary => "it is binary",
            error.NotFound => "it is not there",
            error.Io => "the read failed",
            error.OutOfMemory => return error.OutOfMemory,
        };
        return std.fmt.allocPrint(rt.gpa, "{s}: cannot read {s}: {s}", .{ settings_mod.file_name, path, why });
    }

    /// Turns the language servers on, unless the environment says not to (`LCOD_NO_LSP` set), and lets the environment name the
    /// server to run for any language (`LCOD_LSP_<NAME>`, from the language table: a command line whose words are separated by
    /// spaces, tabs or line breaks; a value with no words keeps the language's default command). The host calls it at startup with
    /// its environment; `arena` keeps the commands for as long as the runtime lives. A second call replaces the `PATH` copy the
    /// health check probes (no `PATH`: unknown again), and remembers which languages the environment named.
    pub fn configureServers(rt: *Runtime, arena: std.mem.Allocator, env: *const std.process.Environ.Map) !void {
        rt.lsp.enabled = env.get("LCOD_NO_LSP") == null;
        rt.dap.enabled = env.get("LCOD_NO_DAP") == null;
        rt.lsp.path = if (env.get("PATH")) |path| try arena.dupe(u8, path) else null;
        rt.dap.command_from_env = false;
        try runtime_agent.configure(&rt.agent, arena, env);
        if (env.get("LCOD_DAP")) |line| {
            var argv: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
            while (words.next()) |w| try argv.append(arena, w);
            if (argv.items.len > 0) {
                rt.dap.command = argv.items;
                rt.dap.command_from_env = true;
            }
        }
        inline for (std.enums.values(syntax.Lang)) |lang| {
            if (env.get(syntax.serverEnvName(lang))) |line| {
                var argv: std.ArrayList([]const u8) = .empty;
                var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
                while (words.next()) |w| try argv.append(arena, w);
                if (argv.items.len > 0) {
                    rt.lsp.commands.set(lang, argv.items);
                    rt.lsp.from_environment.insert(lang);
                }
            }
        }
    }

    /// One `LanguageHealth` per language of the table, in the table's order; the caller frees the slice. Every string in it is
    /// borrowed: the table's, or the runtime's (the commands and `PATH` live in the host's arena for as long as the runtime does;
    /// `path` and `said` live in the runtime's language-server table, valid until the next call or until that table changes).
    /// Nothing is started: the `found` fields are `access` calls on `PATH`, and the state is what the server table already says.
    /// See `health.zig` for what each field means.
    pub fn languageHealth(rt: *Runtime, gpa: std.mem.Allocator) ![]core.LanguageHealth {
        const out = try gpa.alloc(core.LanguageHealth, syntax.table.len);
        errdefer gpa.free(out);
        for (syntax.table, out, 0..) |row, *h, i| {
            const command = rt.lsp.commands.get(row.lang) orelse &.{};
            const state = rt.serverState(row.lang, command.len != 0);
            // where the program is (and how many copies are behind it): only a command has a place to look for
            const where_ = if (command.len == 0)
                lsp.program.Where{ .first = null, .others = 0 }
            else
                try lsp.program.whereIs(rt.gpa, rt.io, command[0], rt.lsp.path);
            rt.lsp.setPath(rt.gpa, row.lang, where_);
            h.* = .{
                .title = row.title,
                .variable = syntax.server_env_names[i],
                .extensions = row.extensions,
                .syntax = true,
                .command = command,
                .source = if (rt.lsp.from_environment.contains(row.lang)) .environment else .table,
                .found = if (command.len == 0) null else lsp.program.availableIn(rt.io, command[0], rt.lsp.path),
                .state = state,
                .features = rt.serverFeatures(row.lang),
                .open_buffers = rt.openBuffersOf(row.lang),
                .hint = row.hint,
                .path = rt.lsp.pathOf(row.lang),
                .also_on_path = rt.lsp.otherCopiesOf(row.lang),
                .said = if (state == .failed or state == .ended) rt.lsp.saidOf(row.lang) else "",
            };
        }
        return out;
    }

    /// The configurations of `.lcod/launch.zon` for the launch picker (see `launch_info.zig`); free it with `LaunchList.deinit`. Reads the file; starts nothing.
    pub fn launchList(rt: *Runtime, gpa: std.mem.Allocator) !core.LaunchList {
        return runtime_dap.launchList(rt, gpa);
    }

    /// What `F5` would do now: `start_last`, `start_default` or `pick` (see `LaunchPlan`).
    pub fn launchPlan(rt: *Runtime, gpa: std.mem.Allocator) !core.LaunchPlan {
        return runtime_dap.launchPlan(rt, gpa);
    }

    /// The command that starts the debug adapter, by precedence: `LCOD_DAP` (when the host's environment set it), else `config_adapter` when it has words, else the `debugger` command of the
    /// table row of `lang` (null for none), else the runtime's default (`dap.command`). Borrowed.
    pub fn debuggerCommand(rt: *const Runtime, config_adapter: []const []const u8, lang: ?syntax.Lang) []const []const u8 {
        if (rt.dap.command_from_env) return rt.dap.command;
        if (config_adapter.len > 0) return config_adapter;
        if (lang) |l| if (syntax.info(l).debugger) |command| return command;
        return rt.dap.command;
    }

    /// The debugger's and git's state, and whether servers are on, for the health check.
    pub fn toolHealth(rt: *const Runtime) core.ToolHealth {
        const command = rt.dap.command;
        return .{
            .servers_enabled = rt.lsp.enabled,
            .debugger_enabled = rt.dap.enabled,
            .debugger_command = command,
            .debugger_found = if (command.len == 0) null else lsp.program.availableIn(rt.io, command[0], rt.lsp.path),
            .git_enabled = rt.vcs.enabled,
            .git_found = lsp.program.availableIn(rt.io, "git", rt.lsp.path),
        };
    }

    /// What one language's server is doing this session: no command is `none` whatever the switch, servers off is `disabled`, a
    /// language no file has needed is `not_started`; a server whose start failed (or whose session died before it was ready) is
    /// `failed`, one that was ready and went away is `ended`, and one that is up (or still starting) is `running`.
    fn serverState(rt: *const Runtime, lang: syntax.Lang, has_command: bool) core.ServerState {
        if (!has_command) return .none;
        if (!rt.lsp.enabled) return .disabled;
        for (rt.lsp.servers.items) |sv| {
            if (sv.lang != lang) continue;
            if (sv.client) |client| {
                if (client.session.state != .dead) return .running;
                return if (client.session.was_ready) .ended else .failed;
            }
            return if (sv.was_ready) .ended else .failed;
        }
        return .not_started;
    }

    /// The capabilities one language's server advertised in its `initialize` answer; all false without a session.
    fn serverFeatures(rt: *const Runtime, lang: syntax.Lang) core.ServerFeatures {
        for (rt.lsp.servers.items) |sv| {
            if (sv.lang != lang) continue;
            const client = sv.client orelse return .{};
            const f = client.session.features;
            return .{
                .completion = f.completion,
                .hover = f.hover,
                .definition = f.definition,
                .references = f.references,
                .rename = f.rename,
                .formatting = f.formatting,
                .range_formatting = f.range_formatting,
                .code_actions = f.code_actions,
                .symbols = f.symbols,
                .workspace_symbols = f.workspace_symbols,
                .implementations = f.implementations,
                .type_definition = f.type_definition,
            };
        }
        return .{};
    }

    /// How many open buffers are files of `lang`.
    fn openBuffersOf(rt: *const Runtime, lang: syntax.Lang) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const path = rt.ws.pathAtIndex(i) orelse continue;
            const found = syntax.langForPath(path) orelse continue;
            if (found == lang) n += 1;
        }
        return n;
    }

    /// The names of the theme files: the `.zon` files (not folders, not other files) of the `themes` folder next to the settings file (`settings_path`), without the extension, sorted, at most `max_theme_files`.
    /// Empty when there is no settings place or no folder. Free with `freeNames`.
    pub fn themeNames(rt: *Runtime, gpa: std.mem.Allocator) ![][]u8 {
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |n| gpa.free(n);
            out.deinit(gpa);
        }
        const folder = (try themeFolder(rt, gpa)) orelse return try gpa.alloc([]u8, 0);
        defer gpa.free(folder);
        var dir = std.Io.Dir.cwd().openDir(rt.io, folder, .{ .iterate = true }) catch return try gpa.alloc([]u8, 0);
        defer dir.close(rt.io);
        var it = dir.iterate();
        while (out.items.len < max_theme_files) {
            const entry = (it.next(rt.io) catch break) orelse break;
            if (entry.name.len <= ".zon".len or entry.name[0] == '.') continue;
            if (!std.mem.endsWith(u8, entry.name, ".zon")) continue;
            const regular = switch (entry.kind) {
                .file => true,
                // A symbolic link is fine when it leads to a file, not when it leads to a folder.
                .sym_link => (dir.statFile(rt.io, entry.name, .{}) catch continue).kind != .directory,
                else => false,
            };
            if (!regular) continue;
            const name = try gpa.dupe(u8, entry.name[0 .. entry.name.len - ".zon".len]);
            errdefer gpa.free(name);
            try out.append(gpa, name);
        }
        std.mem.sort([]u8, out.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return try out.toOwnedSlice(gpa);
    }

    /// The text of `themes/<name>.zon` next to the settings file; owned by `gpa`. `error.NotFound` for no such file (and for no settings place), `error.TooBig` for a file over `max_theme_bytes`, and
    /// `error.BadName` for a name that is not a plain file name (empty, a separator, `..`, longer than `settings.theme_name_max`): it never reads outside the folder.
    pub fn readTheme(rt: *Runtime, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        if (!themeNameOk(name)) return error.BadName;
        const folder = (try themeFolder(rt, gpa)) orelse return error.NotFound;
        defer gpa.free(folder);
        const leaf = try std.fmt.allocPrint(gpa, "{s}.zon", .{name});
        defer gpa.free(leaf);
        const path = try std.fs.path.join(gpa, &.{ folder, leaf });
        defer gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(rt.io, path, gpa, .limited(max_theme_bytes + 1)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong, error.FileTooBig => error.TooBig,
            error.FileNotFound, error.NotDir => error.NotFound,
            else => error.Io,
        };
    }

    /// The folder theme files live in: `themes` beside `settings_path`; null when there is no settings place.
    fn themeFolder(rt: *const Runtime, gpa: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
        const path = rt.settings_path orelse return null;
        const dir = std.fs.path.dirname(path) orelse return null;
        return try std.fs.path.join(gpa, &.{ dir, "themes" });
    }

    /// Whether `name` can name a theme file: not empty, at most `settings.theme_name_max` bytes, no separator, no `..`, no leading dot
    /// and no `.zon` extension (the caller adds that). The same rule `settings.parse` applies.
    fn themeNameOk(name: []const u8) bool {
        if (name.len == 0 or name.len > settings_mod.theme_name_max) return false;
        if (name[0] == '.') return false;
        if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
        if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
        if (std.mem.indexOf(u8, name, "..") != null) return false;
        if (std.mem.endsWith(u8, name, ".zon")) return false;
        return true;
    }

    pub fn freeNames(gpa: std.mem.Allocator, names: [][]u8) void {
        for (names) |n| gpa.free(n);
        gpa.free(names);
    }

    // ---- reading ----

    /// Tells the current buffer how many display cells wide the text area is (see `Buffer.setViewWidth`): do it before the
    /// `snapshot` that paints the frame, so the view can follow the caret sideways. Until a host calls it, the view never
    /// scrolls sideways.
    pub fn setViewWidth(rt: *Runtime, cols: usize) void {
        rt.setViewWidthOf(rt.focusedView(), cols);
    }

    /// The view that has the focus: the one commands act on, and the one `snapshot` and `setViewWidth` mean. A host keeps `ViewId`s, one per pane
    /// (`docs/design-views.md`), and gives the focus to a pane's view with `run(.{ .view = .{ .focus = id } })`.
    pub fn focusedView(rt: *const Runtime) core.ViewId {
        return rt.ws.focusedView();
    }

    /// The shown views, in the order they were made, and which buffer each shows (a pane keeps its id when it shows another file).
    pub fn views(rt: *const Runtime, gpa: std.mem.Allocator) ![]core.ViewInfo {
        return rt.ws.views(gpa);
    }

    /// The buffer a shown view shows; null for an unknown or a hidden view.
    pub fn viewBuffer(rt: *const Runtime, view: core.ViewId) ?core.BufferId {
        return rt.ws.viewBuffer(view);
    }

    /// One selection of a view: where it started and where its caret is, in bytes from the start of the text (`anchor == head` for a caret).
    pub const Caret = struct { anchor: usize, head: usize };

    /// The selections of a view, in the order of the text, and which one is the primary (what the status line follows).
    pub const ViewCarets = struct {
        carets: []Caret,
        primary: usize,

        pub fn deinit(c: ViewCarets, gpa: std.mem.Allocator) void {
            gpa.free(c.carets);
        }
    };

    /// The selections of any shown view, the focused one or not, without moving the focus or changing anything (the text's version least of all). Null for an unknown or a
    /// hidden view. A copy: it is valid until the caller frees it (`ViewCarets.deinit`).
    pub fn selectionsOf(rt: *const Runtime, gpa: std.mem.Allocator, view: core.ViewId) !?ViewCarets {
        const id = rt.ws.viewBuffer(view) orelse return null;
        const ed = rt.ws.bufferOf(id) orelse return null;
        const found = ed.viewSelections(view) orelse return null;
        const carets = try gpa.alloc(Caret, found.sels.len);
        for (found.sels, carets) |sel, *c| c.* = .{ .anchor = sel.anchor, .head = sel.head };
        return .{ .carets = carets, .primary = found.primary };
    }

    /// The buffer of a shown view, to take its snapshot or lay it out; null for an unknown or a hidden view.
    fn bufferOfView(rt: *const Runtime, view: core.ViewId) ?*core.Buffer {
        const id = rt.ws.viewBuffer(view) orelse return null;
        return rt.ws.bufferOf(id);
    }

    /// `setViewWidth` for any shown view (an unknown one: nothing).
    pub fn setViewWidthOf(rt: *Runtime, view: core.ViewId, cols: usize) void {
        const ed = rt.bufferOfView(view) orelse return;
        const previous = ed.activeView();
        if (previous == view) return ed.setViewWidth(cols);
        ed.activateViewQuiet(view) catch {
            // `activateView` can fail after the two states have traded places (the incoming search's decorations); put the focus back.
            if (ed.activeView() != previous) ed.activateViewQuiet(previous) catch {};
            return;
        };
        ed.setViewWidth(cols);
        ed.activateViewQuiet(previous) catch {};
    }

    /// `snapshot` for any shown view, not only the focused one: the rows, carets and modes of that view (its own scroll, carets and search), and the name, file
    /// and state of the buffer it shows. The focus does not move and nothing the focused view has changes. True if anything changed since the last call
    /// with this `snap`; false for a view that is not shown, which leaves `snap` as it was. A host keeps one `Snapshot` per pane.
    ///
    /// Asking again with nothing changed gives false for every view, in any order: drawing a pane must not make the others look changed.
    pub fn snapshotOf(rt: *Runtime, view: core.ViewId, snap: *core.Snapshot, visible: usize, extra: usize) !bool {
        const id = rt.ws.viewBuffer(view) orelse return false;
        const ed = rt.ws.bufferOf(id) orelse return false;
        // Another view of the document has the focus: this view's state is parked. Bring it in, take the snapshot, and give the buffer
        // its own active view back. Only the buffer is swapped, never the workspace's focus.
        const previous = ed.activeView();
        const swapped = previous != view;
        const before = ed.version();
        if (swapped) {
            ed.activateViewQuiet(view) catch |err| {
                if (ed.activeView() != previous) ed.activateViewQuiet(previous) catch {};
                ed.restoreVersion(before);
                return err;
            };
        }
        const changed = rt.snapshotBuffer(ed, id, snap, visible, extra) catch |err| {
            if (swapped) ed.activateViewQuiet(previous) catch {};
            ed.restoreVersion(before);
            return err;
        };
        if (swapped) ed.activateViewQuiet(previous) catch {};
        // `update` lays the view out, and `setViewSize` counts a move in the buffer's counter. That move is this view's change (the returned
        // `changed` says so), but it is not a change to the text: keeping the counter would make every other pane's snapshot look stale and
        // would rebuild this one every frame. Put the counter back and tell `snap` what it settled at.
        ed.restoreVersion(before);
        snap.settleVersion(before);
        return changed;
    }

    /// Brings `snap` up to date for a view of `visible` rows (and `extra` partly visible ones): the current buffer's rows,
    /// carets and modes, and its name, file and state. True if anything changed since the last call.
    pub fn snapshot(rt: *Runtime, snap: *core.Snapshot, visible: usize, extra: usize) !bool {
        return rt.snapshotOf(rt.focusedView(), snap, visible, extra);
    }

    /// `snapshotOf` for a buffer whose view has already been made active: the rows of `ed`, and its name, file and state as the workspace has
    /// them under `id`.
    fn snapshotBuffer(rt: *Runtime, ed: *core.Buffer, id: core.BufferId, snap: *core.Snapshot, visible: usize, extra: usize) !bool {
        // before the rows are built: they take their change mark from these
        const branch_changed = try snap.setBranch(rt.vcsBranch());
        const root_changed = try snap.setRoot(rt.root);
        const changes_changed = try snap.setLineChanges(ed.changeMarks());
        const rows_changed = try snap.update(ed, visible, extra);
        const meta_changed = try snap.setMeta(.{
            .name = rt.ws.nameOf(id) orelse "",
            .path = rt.ws.pathOf(id),
            .dirty = ed.isDirty(),
            .conflict = rt.ws.conflictOf(id),
            .crlf = rt.ws.eolOf(id) == .crlf,
            .language = if (runtime_syntax.langOf(rt.ws.pathOf(id) orelse "", ed)) |lang| syntax.info(lang).title else "Text",
            .utf8 = rt.ws.utf8Of(id),
            .index = rt.ws.indexOf(id) orelse 0,
            .count = rt.ws.count(),
        });
        const diag_changed = try snap.setDiagnostic(rt.diagnosticAtCaret(id, ed));
        const debug_changed = try snap.setDebug(rt.debugStatus());
        const checks_changed = snap.disk_checks != rt.settings.disk_checks;
        snap.disk_checks = rt.settings.disk_checks;
        // Whether a breakpoint's row says the adapter could not place it: the session knows, and it changes without the text changing.
        const unverified_changed = if (rt.dap.client) |c| blk: {
            const path = rt.ws.pathOf(id) orelse break :blk snap.clearUnverified();
            break :blk snap.setUnverified(&c.session, path);
        } else snap.clearUnverified();
        const hover_changed = try snap.setHover(rt.hoverShown());
        return rows_changed or meta_changed or diag_changed or debug_changed or hover_changed or branch_changed or root_changed or changes_changed or unverified_changed or checks_changed;
    }

    /// The most serious diagnostic the language server gave for where the primary caret is, with its text.
    fn diagnosticAtCaret(rt: *const Runtime, id: core.BufferId, ed: *core.Buffer) ?@import("snapshot.zig").Diagnostic {
        const doc = for (rt.lsp.docs.items) |*d| {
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

    /// The whole text of the current buffer, as bytes (line ends are `\n`). The caller frees it. For a client that wants the document itself
    /// (`lcod --embed`), not a view of it: a host that paints uses `snapshot`.
    pub fn documentText(rt: *const Runtime, gpa: std.mem.Allocator) ![]u8 {
        return rt.ws.current().text().toOwned(gpa);
    }

    /// The current buffer's selections in order (an empty one is a caret), borrowed until the next command.
    pub fn selections(rt: *const Runtime) []const core.Selection {
        return rt.ws.current().selections();
    }

    /// Which of `selections` is the primary one (the one the view follows).
    pub fn primarySelection(rt: *const Runtime) usize {
        return rt.ws.current().primary;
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

    /// What the version-control service says about a buffer's lines against the last commit (`runtime_vcs.zig`): the gutter's change
    /// marks. A buffer that is gone ignores it. (The service sets them itself; a test drives them through here.)
    pub fn setChangeMarks(rt: *Runtime, id: core.BufferId, marks: []const core.ChangeMark) !void {
        if (rt.ws.bufferOf(id)) |ed| try ed.setChangeMarks(marks);
    }

    // ---- doing ----

    /// Runs a command: the file commands here, everything else on the workspace.
    pub fn run(rt: *Runtime, cmd: core.Command) Error!void {
        rt.last_run = std.Io.Timestamp.now(rt.io, .awake);
        try rt.runCommand(cmd);
        rt.syncBuffers(); // a file opened or saved under another name has another kind of comment
        try rt.serviceSyntax(); // the text may have changed
        runtime_expand.afterCommand(rt, cmd);
        try runtime_pairs.updateMarks(rt);
        try rt.autoCompleteAfter(cmd);
        // An edit may have moved or deleted a breakpoint's line, and a buffer may have opened, closed or changed its file: the debug
        // pane's breakpoint rows follow the marks, so the version moves when they do (no work at all while there is no breakpoint).
        runtime_dap.checkBreakpoints(rt);
        // A mark moves with its line on every edit: keep the file of the marks with it.
        try runtime_marks.afterCommand(rt);
    }

    fn runCommand(rt: *Runtime, cmd: core.Command) Error!void {
        switch (cmd) {
            .file => |f| switch (f) {
                .open => |p| _ = try rt.openFile(p),
                .save => try rt.saveFormatted(),
                .save_overwrite => try rt.save(true),
                .save_as => |p| try rt.saveAs(p),
                .reload => try rt.reload(false),
                .revert => try rt.reload(true),
                .set_root => |p| try rt.setRoot(p),
                .open_settings => try rt.openSettings(),
                .save_all => try rt.saveAll(),
            },
            .goto_pair => try runtime_pairs.gotoPair(rt),
            .select_pair => try runtime_pairs.selectPair(rt),
            .expand_selection => try runtime_expand.expand(rt),
            .shrink_selection => try runtime_expand.shrink(rt),
            .newline => try runtime_indent.newline(rt),
            .insert => |t| try runtime_autoclose.typed(rt, t),
            .delete_back => try runtime_autoclose.deleteBack(rt),
            .complete => try rt.requestCompletion(null),
            .hover => try rt.requestHover(),
            .format => try rt.requestFormat(),
            .format_selection => try rt.requestFormatSelection(),
            .references => try rt.requestReferences(),
            .symbols => try rt.requestSymbols(),
            .type_definition => try rt.requestTypeDefinition(),
            .implementations => try rt.requestImplementations(),
            .workspace_symbols => |query| try rt.requestWorkspaceSymbols(query),
            .code_actions => try rt.requestCodeActions(),
            .code_action => |i| try rt.applyCodeAction(i),
            .rename => |name| try rt.requestRename(name),
            .definition => try rt.requestDefinition(),
            .definition_back => try rt.jumpBack(),
            .auto_complete => try rt.toggleAutoComplete(),
            .disk_checks => try rt.toggleDiskChecks(),
            .debug_inspect, .debug_breakpoint, .debug_start, .debug_start_with, .debug_start_builtin, .debug_create_launch, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => try rt.runDebug(cmd),
            .agent_send, .agent_cancel, .agent_new_thread, .agent_answer, .agent_set_command, .agent_set_model, .agent_connect => try runtime_agent.run(rt, cmd),
            .vcs_revert_hunk => try rt.revertHunk(),
            .mark_toggle, .mark_next, .mark_previous, .mark_clear_file, .mark_goto, .mark_remove, .mark_note => try rt.runMarks(cmd),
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
                    .open, .save_as, .set_root, .open_settings => true,
                    .save_all => rt.hasUnsavedFiles(),
                    .save => has_path,
                    .save_overwrite => has_path and conflict,
                    .reload => has_path and !dirty,
                    .revert => has_path and (dirty or conflict),
                };
            },
            .goto_pair, .select_pair => return runtime_pairs.available(rt),
            .expand_selection => return runtime_expand.canExpand(rt),
            .shrink_selection => return runtime_expand.canShrink(rt),
            .complete => return rt.completionReady(),
            .format_selection => return rt.formatSelectionReady(),
            .hover, .definition, .format, .references, .symbols, .type_definition, .implementations, .workspace_symbols, .rename => return rt.completionReady(), // the same: a server that has the document and is ready
            .code_actions => return rt.completionReady(), // the same: the answer may have no action, which is a note
            .code_action => |i| return rt.codeActionAvailable(i),
            .definition_back => return rt.lsp.jumps.items.len > 0,
            .auto_complete, .disk_checks => return true,
            .debug_inspect, .debug_breakpoint, .debug_start, .debug_start_with, .debug_start_builtin, .debug_create_launch, .debug_continue, .debug_next, .debug_step_in, .debug_step_out, .debug_stop => return rt.debugAvailable(cmd),
            .agent_send, .agent_cancel, .agent_new_thread, .agent_answer, .agent_set_command, .agent_set_model, .agent_connect => return runtime_agent.available(rt, cmd),
            .vcs_revert_hunk => return rt.revertHunkAvailable(),
            .mark_toggle, .mark_next, .mark_previous, .mark_clear_file, .mark_goto, .mark_remove, .mark_note => return rt.marksAvailable(cmd),
            else => return rt.ws.available(cmd),
        }
    }

    /// Opens a file in a buffer, or switches to the buffer that already has it, and returns its id. A path that does not
    /// exist gives an empty buffer that creates the file when saved. Null if it failed (an `Event.failed` says why).
    pub fn open(rt: *Runtime, path: []const u8) Error!?core.BufferId {
        const id = try rt.openFile(path);
        // A file that was opened (also one that was already open, which now moves to the front) is a recent file; a
        // failure has none to record.
        if (id) |opened| {
            if (rt.ws.pathOf(opened)) |file| try runtime_recent.recordFile(rt, file);
        }
        rt.syncBuffers();
        try rt.serviceSyntax();
        try runtime_pairs.updateMarks(rt);
        runtime_dap.checkBreakpoints(rt);
        return id;
    }

    pub fn openFile(rt: *Runtime, path: []const u8) Error!?core.BufferId {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);

        if (rt.ws.findByPath(abs)) |id| {
            try rt.ws.run(.{ .buffer = .{ .switch_to = id } });
            try rt.vcsFileChanged(id);
            return id;
        }

        var disk: ?Disk = null;
        var bytes: []u8 = &.{};
        defer if (disk != null) rt.gpa.free(bytes);
        var eol_kind: eol.Eol = .lf;
        var utf8 = true;
        if (rt.read(abs)) |r| {
            bytes = r.bytes;
            disk = r.disk;
            utf8 = std.unicode.utf8ValidateSlice(bytes);
            if (!utf8) try rt.setNote("the file is not valid UTF-8: its bytes are kept as they are", .{});
            eol_kind = eol.detect(bytes);
            if (eol_kind == .crlf) {
                // the text holds no `\r`; the entry remembers that a save writes them back
                const lf = try eol.toLf(rt.gpa, bytes);
                rt.gpa.free(bytes);
                bytes = lf;
            }
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotFound => {}, // a new file: lf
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
            rt.ws.setEol(id, eol_kind);
            rt.ws.setUtf8(id, utf8);
            try runtime_marks.applyToBuffer(rt, id);
            try runtime_marks.afterCommand(rt);
            try rt.vcsFileChanged(id);
            return id;
        }
        const id = try rt.ws.open(name, bytes);
        errdefer rt.ws.run(.{ .buffer = .close }) catch {};
        try rt.ws.setFile(id, abs, name, disk);
        rt.ws.setEol(id, eol_kind);
        rt.ws.setUtf8(id, utf8);
        try runtime_marks.applyToBuffer(rt, id);
        try runtime_marks.afterCommand(rt);
        try rt.vcsFileChanged(id);
        return id;
    }

    /// `file.save`: with `settings.format_on_save` and a ready server for the file, asks for the formatting and writes the file when it is in (see
    /// `runtime_lsp.formatThenSave`); otherwise the plain save. The write is not here but in the server loop (`takeFormatReply`), once the
    /// formatted text is in the buffer; a save for the same buffer that already waits does nothing more.
    fn saveFormatted(rt: *Runtime) Error!void {
        const id = rt.ws.currentId();
        if (!rt.settings.format_on_save or rt.ws.pathOf(id) == null) return rt.save(false);
        if (rt.lsp.save_after_format == id) return; // that save is already waiting for its formatting
        if (try rt.formatThenSave()) return;
        try rt.save(false);
    }

    /// After editing buffers outside `run` (replace in files): the same follow-up `run` does, so a buffer opened for the command has
    /// its comment prefix and settings, and the parser sees the new text.
    pub fn afterEdit(rt: *Runtime) Error!void {
        rt.syncBuffers();
        try rt.serviceSyntax();
        runtime_dap.checkBreakpoints(rt);
        try runtime_marks.afterCommand(rt);
    }

    /// `file.save_all`: every buffer with a file and unsaved changes is written, as `save` writes the current one (one `saved` event each, a `failed` event for
    /// each that could not be). The current buffer stays current.
    fn saveAll(rt: *Runtime) Error!void {
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const id = rt.ws.idAt(i);
            if (rt.ws.pathOf(id) == null) continue; // a scratch buffer has nowhere to go
            const ed = rt.ws.bufferOf(id) orelse continue;
            if (!ed.isDirty()) continue;
            // Never switches buffers: a conflict is this buffer's `failed` event and the loop goes on.
            try rt.saveBuffer(id, false);
        }
    }

    /// Whether some buffer with a file has unsaved changes (`save_all` has something to do).
    fn hasUnsavedFiles(rt: *const Runtime) bool {
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const id = rt.ws.idAt(i);
            if (rt.ws.pathOf(id) == null) continue;
            const ed = rt.ws.bufferOf(id) orelse continue;
            if (ed.isDirty()) return true;
        }
        return false;
    }

    fn save(rt: *Runtime, overwrite: bool) Error!void {
        return rt.saveBuffer(rt.ws.currentId(), overwrite);
    }

    /// `save` of the buffer `id`, whether it is the current one or not: the `saved` event and a failure name it. The server loop writes a
    /// buffer that was formatted for a save after the user has switched away from it.
    pub fn saveBuffer(rt: *Runtime, id: core.BufferId, overwrite: bool) Error!void {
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
        // a save tidies the text first (one undo step of its own), so the buffer and the file agree; a refused save never gets here
        if (op == .save or op == .save_as) try runtime_tidy.tidy(rt, id);
        // the text is written piece by piece: it is not necessarily one slice, and the save is atomic (see atomic_write.zig)
        const parts = ed.text().chunks(0, ed.text().len());
        const Source = struct {
            parts: @TypeOf(parts),
            /// Sees every piece on its way out (before any `\r` is put back, which changes nothing about UTF-8).
            check: *eol.Utf8Check,

            pub fn next(s: *@This()) anyerror!?[]const u8 {
                const part = s.parts.next() orelse return null;
                s.check.add(part);
                return part;
            }
        };
        var utf8_check: eol.Utf8Check = .{};
        var source: Source = .{ .parts = parts, .check = &utf8_check };
        if (rt.ws.eolOf(id) == .crlf) {
            var crlf = eol.CrlfSource(Source).init(source);
            atomic_write.write(rt.io, rt.gpa, path, &crlf) catch |err| return rt.fail(op, mapWriteError(err), id);
        } else {
            atomic_write.write(rt.io, rt.gpa, path, &source) catch |err| return rt.fail(op, mapWriteError(err), id);
        }
        rt.ws.setUtf8(id, utf8_check.valid());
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
        try rt.vcsFileChanged(id);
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
        const utf8 = std.unicode.utf8ValidateSlice(r.bytes);
        if (!utf8) try rt.setNote("the file is not valid UTF-8: its bytes are kept as they are", .{});
        const eol_kind = eol.detect(r.bytes);
        const text = if (eol_kind == .crlf) try eol.toLf(rt.gpa, r.bytes) else r.bytes;
        defer if (eol_kind == .crlf) rt.gpa.free(text);
        try ed.load(text);
        try runtime_marks.applyToBuffer(rt, id);
        try runtime_marks.afterCommand(rt);
        rt.ws.setEol(id, eol_kind);
        rt.ws.setUtf8(id, utf8);
        rt.ws.setDisk(id, r.disk);
        rt.ws.setConflict(id, false);
        try rt.push(.{ .reloaded = id });
        try rt.vcsFileChanged(id);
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
        // The new root is a recent directory at once (and the first one): recorded before the old one is freed, so a
        // failure here still has `old` to put back.
        try runtime_recent.recordDir(rt, rt.root);
        rt.gpa.free(old);
        // The marks of the project are the new root's: read them, and the next command writes the open buffers' into its file.
        try runtime_marks.load(rt);
    }

    // ---- comments ----

    /// What starts a line comment in a file of this name, by its extension (compared without case) or by its whole base name (`Makefile`,
    /// `CMakeLists.txt`); "" for one with no known kind (the buffer then has nothing to toggle).
    pub fn commentPrefixFor(path: []const u8) []const u8 {
        // One row per prefix: the extensions and the whole base names that use it. Names are compared as they are, since `Dockerfile` and
        // `DOCKERFILE` need not be the same file; the extension carries the kind, and case is not part of it.
        const kinds = [_]struct { prefix: []const u8, exts: []const u8, names: []const u8 }{
            // The C-like languages, the JavaScript and TypeScript family, and the other web and mobile kinds.
            .{
                .prefix = "//",
                .exts = ".zig .zon .c .h .cc .cpp .hpp .rs .go .js .jsx .ts .tsx .mjs .java .cs .swift .kt .dart .scala .php .jsonc",
                .names = "",
            },
            // Python, Ruby, Nix, the shell family and its config formats, Perl and R; and the build and ignore files a project root has.
            .{ .prefix = "#", .exts = ".py .sh .bash .toml .yml .yaml .rb .nix .conf .mk .pl .r", .names = "Dockerfile Makefile CMakeLists.txt .gitignore" },
            // The Lisp and Emacs family.
            .{ .prefix = ";", .exts = ".el .lisp .clj", .names = "" },
            // Lua and SQL, and the line comment Haskell and Elm share.
            .{ .prefix = "--", .exts = ".lua .sql .hs .elm", .names = "" },
            // TeX.
            .{ .prefix = "%", .exts = ".tex", .names = "" },
        };
        const base = std.fs.path.basename(path);
        const ext = std.fs.path.extension(base);
        for (kinds) |kind| {
            var exts = std.mem.tokenizeScalar(u8, kind.exts, ' ');
            while (exts.next()) |e| if (std.ascii.eqlIgnoreCase(e, ext)) return kind.prefix;
            var names = std.mem.tokenizeScalar(u8, kind.names, ' ');
            while (names.next()) |n| if (std.mem.eql(u8, n, base)) return kind.prefix;
        }
        return "";
    }

    /// Gives every buffer what the runtime knows about it: the comment prefix of its file's kind (`commentPrefixFor`; none for a buffer
    /// with no file), and the settings a buffer holds (`tab_width`). Called when a file is opened or saved under another name and after
    /// the settings load.
    fn syncBuffers(rt: *Runtime) void {
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const ed = rt.ws.bufferOf(rt.ws.idAt(i)) orelse continue;
            const want = if (rt.ws.pathAtIndex(i)) |p| commentPrefixFor(p) else "";
            if (!std.mem.eql(u8, ed.comment_prefix, want)) ed.comment_prefix = want;
            if (ed.tab_width != rt.settings.tab_width) ed.tab_width = rt.settings.tab_width;
        }
    }

    // ---- notes ----

    /// A word for the host to say once, or null when there is none since the last call. Valid until the next command or poll.
    pub fn takeNote(rt: *Runtime) ?[]const u8 {
        if (!rt.note_new) return null;
        rt.note_new = false;
        return rt.note;
    }

    /// Sets the note (`takeNote`).
    pub fn setNote(rt: *Runtime, comptime fmt: []const u8, args: anytype) Error!void {
        const text = try std.fmt.allocPrint(rt.gpa, fmt, args);
        rt.gpa.free(rt.note);
        rt.note = text;
        rt.note_new = true;
        rt.redraw = true;
    }

    // ---- watching ----

    /// Looks at the open files when the directory watcher says something changed, and otherwise once at the first poll and every
    /// `watch_safety_s` (a watch can be missed). Where there is no watcher, or a directory it could not watch, the old `poll_interval_ms`
    /// timer stays. Cheap to call every frame.
    pub fn poll(rt: *Runtime) Error!void {
        if (rt.syn.busy) try rt.serviceSyntax(); // a parse in slices goes on at every call, not once per interval
        try rt.serviceDap(); // the adapter, if there is one
        try rt.serviceAgent(); // the agent, if one runs
        try rt.serviceLsp(); // servers are listened to at every call: one poll of a pipe when there is nothing
        // One read of the watcher per poll: the disk check and version control read the same answer.
        rt.watch_changed = false;
        if (rt.watch.active() and (rt.settings.disk_checks or rt.vcs.enabled or rt.tree.dirs.items.len > 0)) {
            rt.syncWatch();
            rt.watch_changed = rt.watch.take();
            if (rt.watch_changed) runtime_tree.touched(rt);
        }
        try runtime_recover.service(rt); // before the disk check's early return: it has its own times
        try rt.serviceVcs(); // the branch, and the marks once the text is quiet (nothing at all when it is off)
        const now = std.Io.Timestamp.now(rt.io, .awake);
        const watched = rt.diskWatched();
        if (rt.last_poll) |last| {
            const elapsed_ms = @divTrunc(last.durationTo(now).nanoseconds, std.time.ns_per_ms);
            const due = if (watched)
                rt.watch_changed or elapsed_ms >= watch_safety_ms
            else
                elapsed_ms >= rt.poll_interval_ms;
            if (!due) return;
        }
        rt.last_poll = now;
        runtime_tree.touched(rt); // the safety net's turn: a tree looks again
        if (rt.settings.disk_checks) try rt.check();
    }

    /// How long a host may go without looking when the disk is covered by a complete watcher: a safety net for a change the system did
    /// not report (a queue overflow, a directory replaced underneath the watch). The watcher itself wakes the host at once.
    pub const watch_safety_ms: u32 = 30_000;
    pub const watch_safety_s: f32 = @as(f32, @floatFromInt(watch_safety_ms)) / 1000.0;

    /// The shortest a host sleeps when version control has an event waiting for its interval to pass (`idleWake`).
    pub const watch_min_wake_s: f32 = 0.05;

    /// A hash of everything the watcher should be watching: the root, the repository's git directory (when there is one), and the path of
    /// every open buffer. A different hash means the set changed; the same one means the watcher already has it.
    fn watchSignature(rt: *const Runtime) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(rt.root);
        h.update(if (rt.vcs.enabled) "vcs on" else "vcs off");
        if (rt.vcs.enabled and rt.vcs.repo != null) {
            h.update("git");
            h.update(rt.vcs.repo.?.git_dir);
        } else {
            h.update("no git");
        }
        const count = rt.ws.count();
        h.update(std.mem.asBytes(&count));
        var i: usize = 0;
        while (i < count) : (i += 1) {
            if (rt.ws.pathOf(rt.ws.idAt(i))) |path| {
                h.update("path");
                h.update(path);
            } else h.update("no path");
        }
        for (rt.tree.dirs.items) |d| {
            h.update("tree");
            h.update(d);
        }
        return h.final();
    }

    /// Whether the watcher was given the set that is open now (and every directory in it could be watched).
    fn watchCovers(rt: *const Runtime) bool {
        return rt.watch.active() and rt.watch_synced and rt.watch_sig == rt.watchSignature() and rt.watch.complete();
    }

    /// Whether the disk checks are event-driven now: a complete watcher has the root and every open file's directory.
    fn diskWatched(rt: *const Runtime) bool {
        return rt.settings.disk_checks and rt.watchCovers();
    }

    /// Whether version control can be woken by the watcher: it has the repository's git directory and every directory in the watched set.
    pub fn gitWatched(rt: *const Runtime) bool {
        return rt.vcs.enabled and rt.vcs.repo != null and rt.watchCovers();
    }

    /// Gives the watcher the directories to watch when the set changed: the root, the directory of every open buffer with a path, and the
    /// repository's git directory. A resync removes the old watches first; the events that leaves behind are not changes.
    fn syncWatch(rt: *Runtime) void {
        const sig = rt.watchSignature();
        if (rt.watch_synced and rt.watch_sig == sig) return;
        rt.watch.clear(rt.gpa);
        rt.watch.add(rt.gpa, rt.root);
        var i: usize = 0;
        while (i < rt.ws.count()) : (i += 1) {
            const path = rt.ws.pathOf(rt.ws.idAt(i)) orelse continue;
            if (std.fs.path.dirname(path)) |dir| rt.watch.add(rt.gpa, dir);
        }
        if (rt.vcs.enabled) if (rt.vcs.repo) |*repo| rt.watch.add(rt.gpa, repo.git_dir);
        for (rt.tree.dirs.items) |d| rt.watch.add(rt.gpa, d);
        rt.watch_sig = sig;
        rt.watch_synced = true;
    }

    /// Whether a service has work it left for later (a parse that did not finish in its slice): a host calls `poll` again
    /// soon rather than waiting for its next tick.
    pub fn busy(rt: *const Runtime) bool {
        return rt.syn.busy;
    }

    /// How long a host with nothing to do may sleep before it calls `poll` again, in seconds. A quarter of a second while a language server or a debug adapter is running
    /// (their answers wait in a pipe until `poll` reads them) and a command ran in the last `busy_window_s` seconds (the user is at work: a hover, a completion or a
    /// diagnostic should show quickly); one second when such a service runs and the window has been idle (what arrives then is not waited for); `watch_safety_s`
    /// when the disk is covered by a complete watcher (the watcher wakes the host, the safety net is not a timer), `poll_interval_ms` when it is not (a directory
    /// that could not be watched), and the time left when version control waits out its interval after an event. A host that sleeps for input and nothing else gets
    /// the idle CPU down to nothing.
    pub fn idleWake(rt: *const Runtime) f32 {
        return runtime_recover.idleWake(rt, rt.vcsIdleWake(rt.baseIdleWake()));
    }

    fn baseIdleWake(rt: *const Runtime) f32 {
        const timer = @as(f32, @floatFromInt(rt.poll_interval_ms)) / 1000.0;
        // A files tree that shows folders watches them whatever the disk checks say.
        const tree_open = rt.tree.dirs.items.len > 0;
        // A service with a descriptor is listened to, not looked for on a timer; with none (Windows) the old timer stays.
        const service_disk = if (rt.settings.disk_checks) timer else disk_off_wake_s;
        var probe: [max_watch_fds]i32 = undefined;
        if (rt.serviceCount() > 0 and rt.serviceWatchFds(&probe) > 0) {
            // The servers' answers wake the host: what is left for a timer is the disk, and a complete watcher covers that too.
            const covered = (!rt.settings.disk_checks and !tree_open) or rt.watchCovers();
            return if (covered) watch_safety_s else @max(service_disk, 1.0);
        }
        if (rt.dap.client != null) return 0.25; // a debugger answers a step the user waits for
        const disk = if (!rt.settings.disk_checks and !tree_open)
            watch_safety_s // not looking at the disk: nothing to poll for
        else if (rt.watchCovers())
            watch_safety_s // the watcher wakes the host; this is only a safety net
        else
            timer;
        if (rt.lsp.servers.items.len == 0) return disk;
        const last = rt.last_run orelse return 1.0;
        const now = std.Io.Timestamp.now(rt.io, .awake);
        const idle_ns = last.durationTo(now).nanoseconds;
        return if (idle_ns < busy_window_s * std.time.ns_per_s) 0.25 else @max(service_disk, 1.0);
    }

    /// A git check whose event arrived inside its interval waits for the interval to end: the host sleeps the time left (never less than
    /// `watch_min_wake_s`) so the burst of events is one run, not none.
    fn vcsIdleWake(rt: *const Runtime, wake: f32) f32 {
        if (!rt.gitWatched()) return wake;
        var out = wake;
        if (rt.vcs.head_dirty) out = @min(out, rt.vcsTimeLeft(rt.vcs.head_poll_ms, rt.vcs.last_head_check));
        if (rt.vcs.changed_dirty) out = @min(out, rt.vcsTimeLeft(rt.vcs.changed_poll_ms, rt.vcs.last_changed_check));
        return out;
    }

    fn vcsTimeLeft(rt: *const Runtime, interval_ms: u32, last: ?i96) f32 {
        if (interval_ms == 0) return watch_min_wake_s; // due now: let the host look soon
        const last_ns = last orelse return watch_min_wake_s;
        const now = std.Io.Timestamp.now(rt.io, .awake).nanoseconds;
        const left_ns = @as(i96, interval_ms) * std.time.ns_per_ms - (now - last_ns);
        if (left_ns <= 0) return watch_min_wake_s;
        return @max(watch_min_wake_s, @as(f32, @floatFromInt(left_ns)) / @as(f32, @floatFromInt(std.time.ns_per_s)));
    }

    /// Most descriptors `watchFds` gives: two per running program (its output and its error), for the language servers and the adapter, and one
    /// for the directory watcher.
    pub const max_watch_fds = 64;

    /// How many programs the runtime runs now (language servers that are up, the debug adapter).
    fn serviceCount(rt: *const Runtime) usize {
        var n: usize = if (rt.dap.client != null) 1 else 0;
        if (rt.agent.client != null) n += 1;
        for (rt.lsp.servers.items) |sv| {
            if (sv.client != null) n += 1;
        }
        return n;
    }

    /// Fills `out` with the descriptors of the programs the runtime runs: their answers wait in a pipe until `poll` reads them, so a host that
    /// wakes when one is readable need not wake on a timer to look. Returns how many (none on Windows).
    fn serviceWatchFds(rt: *const Runtime, out: []i32) usize {
        var n: usize = 0;
        var two: [2]i32 = undefined;
        n += runtime_agent.watchFds(rt, out[n..]);
        if (rt.dap.client) |c| for (c.watchFds(&two)) |fd| {
            if (n == out.len) return n;
            out[n] = fd;
            n += 1;
        };
        for (rt.lsp.servers.items) |sv| {
            const c = sv.client orelse continue;
            for (c.watchFds(&two)) |fd| {
                if (n == out.len) return n;
                out[n] = fd;
                n += 1;
            }
        }
        return n;
    }

    /// Fills `out` with the descriptors a host that sleeps may also wake for: the output of every program the runtime runs, and the directory
    /// watcher's when the runtime reads it (for the disk, or for version control's git directory). A host passes them to its window every frame:
    /// the set changes as servers start and end. Returns how many (none on Windows, where a host keeps waking on `idleWake`).
    pub fn watchFds(rt: *const Runtime, out: []i32) usize {
        const n = rt.serviceWatchFds(out);
        if (n < out.len and rt.watcherInUse()) {
            out[n] = rt.watch.fd;
            return n + 1;
        }
        return n;
    }

    /// Whether the watcher's descriptor is one a host should sleep on: it has its watches, and the runtime uses it for the disk or for git.
    fn watcherInUse(rt: *const Runtime) bool {
        if (!rt.watch.active() or !rt.watch_synced) return false;
        return rt.settings.disk_checks or rt.gitWatched() or rt.tree.dirs.items.len > 0;
    }

    /// The wake with disk checks off and a service that has no descriptor to listen to (`idleWake`).
    pub const disk_off_wake_s: f32 = 2.0;

    /// `.disk_checks`: flips `settings.disk_checks` for the session and sets the note "disk checks: on" or "disk checks: off".
    fn toggleDiskChecks(rt: *Runtime) Error!void {
        rt.settings.disk_checks = !rt.settings.disk_checks;
        if (rt.settings.disk_checks) {
            rt.last_poll = null; // one look now: the timer that ran while they were off says nothing
            try rt.setNote("disk checks: on", .{});
        } else try rt.setNote("disk checks: off", .{});
    }

    /// How long after a command the window still counts as busy (`idleWake`).
    pub const busy_window_s = 3;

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
        runtime_dap.checkBreakpoints(rt); // and may have moved a breakpoint's line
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
        return switch (try rt.readDir(abs)) {
            .entries => |entries| entries,
            .failed => |reason| blk: {
                try rt.fail(.list, reason, null);
                break :blk null;
            },
        };
    }

    /// Fills in `size` and `modified` of the first `described_max` entries of a listing of `dir`. A link is described by what it points at.
    pub fn describeEntries(rt: *const Runtime, dir: []const u8, entries: []DirEntry) Error!void {
        const abs = try rt.resolve(dir);
        defer rt.gpa.free(abs);
        var folder = std.Io.Dir.cwd().openDir(rt.io, abs, .{}) catch return; // gone since it was listed: nothing to say
        defer folder.close(rt.io);
        for (entries[0..@min(entries.len, described_max)]) |*e| {
            const stat = folder.statFile(rt.io, e.name, .{}) catch continue;
            e.size = stat.size;
            e.modified = stat.mtime.toSeconds();
        }
    }

    /// Like `listDir`, but a directory that is not there or cannot be read is null with no event: this is what a path being
    /// typed asks (a path that does not exist yet is not a failure), so it must not fill the editor with messages. Only memory
    /// running out is an error. Free it with `freeListing`.
    pub fn listDirQuiet(rt: *const Runtime, path: []const u8) Error!?[]DirEntry {
        const abs = try rt.resolve(path);
        defer rt.gpa.free(abs);
        return switch (try rt.readDir(abs)) {
            .entries => |entries| entries,
            .failed => null,
        };
    }

    /// What reading a directory gave: its entries, or why it could not be read (for the caller to say, or not).
    const DirOutcome = union(enum) { entries: []DirEntry, failed: IoError };

    /// Reads an absolute directory path: the entries, directories first, then by name. No event: what to say about a failure is
    /// the caller's (`listDir` says it, `listDirQuiet` does not).
    fn readDir(rt: *const Runtime, abs: []const u8) Error!DirOutcome {
        var dir = std.Io.Dir.cwd().openDir(rt.io, abs, .{ .iterate = true }) catch |err| {
            const reason = mapOpenError(err);
            if (reason == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = reason };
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
                const reason = mapOpenError(err);
                // an error return runs the errdefer above, which frees the entries read so far; a plain return does not
                if (reason == error.OutOfMemory) return error.OutOfMemory;
                for (out.items) |e| rt.gpa.free(e.name);
                out.deinit(rt.gpa);
                return .{ .failed = reason };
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
        return .{ .entries = try out.toOwnedSlice(rt.gpa) };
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
            error.Binary => .binary,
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

    const IoError = error{ OutOfMemory, NotFound, AccessDenied, IsDirectory, NotDirectory, TooBig, Binary, Io };

    pub fn statOf(rt: *const Runtime, abs: []const u8) IoError!Disk {
        const st = std.Io.Dir.cwd().statFile(rt.io, abs, .{}) catch |err| return mapOpenError(err);
        if (st.kind == .directory) return error.IsDirectory;
        return .{ .mtime_ns = st.mtime.nanoseconds, .size = st.size };
    }

    /// The file's bytes (the caller frees them), checked not to look binary (a NUL in the first `binary_probe` bytes), and what
    /// it looked like. Bytes that are not valid UTF-8 are text: the editor keeps them as they are. The stat is taken before the
    /// read, so a write in between shows up as a change on the next poll instead of being missed.
    pub fn read(rt: *const Runtime, abs: []const u8) IoError!struct { bytes: []u8, disk: Disk } {
        const disk = try rt.statOf(abs);
        const bytes = std.Io.Dir.cwd().readFileAlloc(rt.io, abs, rt.gpa, .limited(max_file_size)) catch |err| {
            return mapOpenError(err);
        };
        errdefer rt.gpa.free(bytes);
        if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, binary_probe)], 0) != null) return error.Binary;
        return .{ .bytes = bytes, .disk = disk };
    }

    // ---- reading a buffer by its id (`runtime_read.zig`) ----

    pub const versionOf = runtime_read.versionOf;
    pub const readBytes = runtime_read.readBytes;
    pub const lineSpan = runtime_read.lineSpan;
    pub const positionOf = runtime_read.positionOf;
    pub const diagnosticsOf = runtime_read.diagnosticsOf;
    pub const changeRuns = runtime_read.changeRuns;

    // ---- changing a buffer by its id, for a peer (`runtime_edit.zig`) ----

    pub const applyEdits = runtime_edit.applyEdits;
    pub const setAnchors = runtime_edit.setAnchors;
    pub const anchors = runtime_edit.anchors;
    pub const undoAuthor = runtime_edit.undoAuthor;

    // ---- the concern files ----

    // Each of these is the function of `runtime_syntax.zig`, `runtime_lsp.zig` or `runtime_dap.zig`, called here as `rt.f(...)`
    // so that every call site keeps working.
    const serviceSyntax = runtime_syntax.serviceSyntax;
    const lspSaved = runtime_lsp.lspSaved;
    const serviceLsp = runtime_lsp.serviceLsp;
    const serviceAgent = runtime_agent.service;
    /// The agent thread as plain rows for a host's pane, made in `arena`; `agentVersion` changes whenever they would be different.
    pub const agentPanel = runtime_agent.panel;
    pub const agentVersion = runtime_agent.version;
    /// The models the agent offered when its session opened, and the command line it runs; see `runtime_agent`.
    pub const agentModels = runtime_agent.models;
    pub const agentModelState = runtime_agent.modelState;
    pub const agentCommandLine = runtime_agent.commandLine;
    const completionReady = runtime_lsp.completionReady;
    const requestCompletion = runtime_lsp.requestCompletion;
    const hoverShown = runtime_lsp.hoverShown;
    /// Forgets the hover text (the box was dismissed); `.hover` asks again.
    pub const clearHover = runtime_lsp.clearHover;
    const requestHover = runtime_lsp.requestHover;
    const requestDefinition = runtime_lsp.requestDefinition;
    const requestFormat = runtime_lsp.requestFormat;
    const requestFormatSelection = runtime_lsp.requestFormatSelection;
    /// Whether `.format_selection` would do something: a ready server and a selection that selects something.
    const formatSelectionReady = runtime_lsp.formatSelectionReady;
    const formatThenSave = runtime_lsp.formatThenSave;
    /// Recent files and recent root directories (absolute paths, most recent first, only what exists now), kept between sessions: see `runtime_recent.zig`.
    pub const recentFiles = runtime_recent.recentFiles;
    /// Keeps the open files and carets in `.lcod/session.zon`, and brings them back (`runtime_session.zig`).
    /// The current file against its committed text, as unified hunks (`diff_view.zig`).
    pub const diffView = diff_view.diffView;
    pub const diffVersion = diff_view.diffVersion;
    pub const sessionSave = runtime_session.sessionSave;
    pub const sessionRestore = runtime_session.sessionRestore;
    /// Unsaved text kept against a crash (`runtime_recover.zig`).
    pub const recoverEnable = runtime_recover.enable;
    pub const recoverRestore = runtime_recover.restore;
    pub const recoverDiscard = runtime_recover.discard;
    pub const recentDirs = runtime_recent.recentDirs;
    pub const freeRecent = runtime_recent.freeRecent;
    /// The changed hunks of the open files, and the breakpoints, as lists of places: see `runtime_changes.zig` and `runtime_breakpoints.zig`.
    pub const changeHits = runtime_changes.changeHits;
    pub const breakpointHits = runtime_breakpoints.breakpointHits;
    /// The diagnostics of every open file as a list of places (errors first): see `runtime_diagnostics.diagnosticHits`.
    pub const diagnosticHits = runtime_diagnostics.diagnosticHits;
    const requestReferences = runtime_lsp.requestReferences;
    const requestSymbols = runtime_lsp.requestSymbols;
    const requestTypeDefinition = runtime_lsp.requestTypeDefinition;
    const requestImplementations = runtime_lsp.requestImplementations;
    const requestWorkspaceSymbols = runtime_lsp.requestWorkspaceSymbols;
    /// The places the last `.implementations` found, once (like `takeReferences`; an answer with none is the note "no implementations found"), and the symbols the last
    /// `.workspace_symbols` found, once (an answer with none is the note "no symbols found"); free the hits with `freeHits`.
    pub const takeImplementations = runtime_lsp.takeImplementations;
    pub const takeWorkspaceSymbols = runtime_lsp.takeWorkspaceSymbols;
    /// The symbols of the document the last `.symbols` asked about, once: null when there is no new answer. One hit per symbol in the order of the text
    /// (`line` and `col` 0-based of where the name is; `text` is the kind and the name, e.g. `fn main`); free them with `freeHits`. An answer with no symbols is not a list:
    /// it is the note "no symbols found".
    pub const takeSymbols = runtime_lsp.takeSymbols;
    const requestRename = runtime_lsp.requestRename;
    /// The name under the caret (letters, digits, `_` and non-ASCII bytes around it, also when the caret is right after it), owned by the caller; null when the caret
    /// is not on or next to one, or there is a selection or more than one caret. What a host offers as the old name in a rename prompt.
    pub const wordAtCaret = runtime_lsp.wordAtCaret;
    /// The titles of the code actions the last `.code_actions` found, once: null when there is no new answer. The items are owned by the runtime and valid until
    /// the next `.code_actions`, or a `.code_action` that refuses them as out of date. An answer with no action that can be applied is not a list: it is the note
    /// "no code actions". A host shows the list and runs `.code_action` with the index of the one chosen.
    pub const takeCodeActions = runtime_lsp.takeCodeActions;
    const requestCodeActions = runtime_lsp.requestCodeActions;
    const applyCodeAction = runtime_lsp.applyCodeAction;
    /// Whether `.code_action` with this index would do something: a list with that many actions.
    const codeActionAvailable = runtime_lsp.codeActionAvailable;

    /// The places the last `.references` found, once: null when there is no new answer. The hits are in the order the server sent them, one per place
    /// (`line` and `col` 0-based, `col` in codepoints, `text` the line trimmed as in search in files); free them with `freeHits`. An answer with no
    /// places is not a list: it is the note "no references found".
    pub const takeReferences = runtime_lsp.takeReferences;
    const jumpBack = runtime_lsp.jumpBack;
    const toggleAutoComplete = runtime_lsp.toggleAutoComplete;
    const autoCompleteAfter = runtime_lsp.autoCompleteAfter;
    const debugStatus = runtime_dap.debugStatus;
    /// A number that changes whenever what `fillDebugPanel` would give changes (the session learned something, the user toggled a row): a host refills its panel only then.
    pub const debugPanelVersion = runtime_dap.debugPanelVersion;
    /// Fills `panel` (after `panel.reset()`) with what the debug pane shows now.
    pub const fillDebugPanel = runtime_dap.fillDebugPanel;
    const marksAvailable = runtime_marks.marksAvailable;
    const runMarks = runtime_marks.runMarks;
    /// The user's markers of every file, by path then line (`runtime_marks.zig`): copied into `arena`, which the caller owns.
    pub const markList = runtime_marks.markList;
    pub const addMark = runtime_marks.addMark;
    pub const removeMark = runtime_marks.removeMark;
    pub const setMarkStatus = runtime_marks.setMarkStatus;
    const debugAvailable = runtime_dap.debugAvailable;
    const runDebug = runtime_dap.runDebug;
    const serviceDap = runtime_dap.serviceDap;

    /// Search in files (see `runtime_search.zig`); free the result with `freeHits`.
    pub const searchProject = runtime_search.searchProject;
    pub const replaceInProject = runtime_search.replaceInProject;
    pub const replace_files_max = runtime_search.replace_files_max;
    /// Whether `spec`'s query can be searched at all (see `runtime_search.zig`): a literal always can, a pattern when it compiles.
    pub const patternValid = runtime_search.patternValid;
    pub const freeHits = runtime_search.freeHits;

    /// Version control (see `runtime_vcs.zig`): the branch for the status bar.
    pub const vcsBranch = runtime_vcs.vcsBranch;
    const serviceVcs = runtime_vcs.serviceVcs;
    const vcsFileChanged = runtime_vcs.vcsFileChanged;
    const revertHunk = runtime_vcs.revertHunk;
    const revertHunkAvailable = runtime_vcs.revertHunkAvailable;
    /// The files that differ from the last commit (modified, added, deleted, renamed, untracked, conflicted), by path: what `git status` said at the last look (`runtime_vcs.zig`), copied into `arena`.
    pub const changedFiles = runtime_vcs.changedFiles;
    /// How many times the list of changed files differed from the one before: a tree reads it again when this moved.
    pub fn changedVersion(rt: *const Runtime) u64 {
        return rt.vcs.changed_version;
    }
    /// The files tree (`runtime_tree.zig`): one directory of the project, the folders the tree shows open (watched), and the counter that moves when the disk may have changed.
    pub const treeList = runtime_tree.treeList;
    pub const setTreeDirs = runtime_tree.setTreeDirs;
    pub const treeEpoch = runtime_tree.treeEpoch;
    pub const treeCreate = runtime_tree.treeCreate;
    pub const treeRename = runtime_tree.treeRename;
    pub const treeDelete = runtime_tree.treeDelete;
};

/// Writes the template a new settings file holds, and flushes it so the file the caller opens is complete on disk.
fn writeTemplate(io: std.Io, file: std.Io.File) !void {
    try file.writeStreamingAll(io, settings_mod.template);
    try file.sync(io);
}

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
    try fx.put("bin", "ok\x00\xfe");
    try testing.expectEqual(@as(?core.BufferId, null), try fx.rt.open("bin"));
    try testing.expectEqual(Event.Reason.binary, fx.lastFailure().?);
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
    try testing.expectEqualStrings("sub" ++ std.fs.path.sep_str ++ "c.txt", fx.rt.ws.currentName());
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
    fx.rt.lsp.enabled = true;
    fx.rt.lsp.commands.set(.zig, fake_argv[0 .. 1 + extra.len]);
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
    fx.rt.lsp.enabled = true;
    fx.rt.lsp.commands.set(.zig, &.{"definitely-not-a-language-server-xyz"});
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
    fx2.rt.lsp.enabled = true;
    fx2.rt.lsp.commands.set(.zig, &.{"true"});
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
    fx.rt.lsp.commands.set(.zig, fake_argv[0..1]); // a server is configured, but `lsp.enabled` stays false
    try fx.put("a.zig", "const x = ERROR;\n");
    _ = try fx.rt.open("a.zig");
    for (0..20) |_| {
        try fx.rt.poll();
        testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try testing.expect(noDiagnostic(&fx));
    try testing.expectEqual(@as(usize, 0), fx.rt.lsp.servers.items.len);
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

test "documentText, selections and primarySelection say what the current buffer holds" {
    var fx: Fixture = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.put("a.txt", "one\ntwo\nthree\n");
    _ = try fx.rt.open("a.txt");
    const whole = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(whole);
    try testing.expectEqualStrings("one\ntwo\nthree\n", whole);
    try testing.expectEqual(@as(usize, 1), fx.rt.selections().len);
    try testing.expectEqual(@as(usize, 0), fx.rt.primarySelection());

    // two carets, then a selection on the second: the list is in text order and the primary is the one that was added last
    try fx.rt.run(.{ .move = .{ .to = 1 } });
    try fx.rt.run(.add_cursor_below);
    try testing.expectEqual(@as(usize, 2), fx.rt.selections().len);
    try testing.expectEqual(@as(usize, 1), fx.rt.selections()[0].head);
    try testing.expectEqual(@as(usize, 5), fx.rt.selections()[1].head);
    try testing.expectEqual(@as(usize, 1), fx.rt.primarySelection());
    try fx.rt.run(.{ .insert = "X" });
    const edited = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(edited);
    try testing.expectEqualStrings("oXne\ntXwo\nthree\n", edited);

    // a different buffer is a different document
    try fx.put("b.txt", "");
    _ = try fx.rt.open("b.txt");
    const empty = try fx.rt.documentText(testing.allocator);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "commentPrefixFor knows the languages the editor highlights or opens every day" {
    const T = Runtime;
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.jsx"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.tsx"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.mjs"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.dart"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.scala"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("a.php"));
    try testing.expectEqualStrings("#", T.commentPrefixFor("a.pl"));
    try testing.expectEqualStrings("#", T.commentPrefixFor("a.r"));
    try testing.expectEqualStrings("#", T.commentPrefixFor("Dockerfile"));
    try testing.expectEqualStrings("#", T.commentPrefixFor("CMakeLists.txt"));
    try testing.expectEqualStrings("#", T.commentPrefixFor("Makefile"));
    try testing.expectEqualStrings("#", T.commentPrefixFor(".gitignore"));
    try testing.expectEqualStrings(";", T.commentPrefixFor("a.el"));
    try testing.expectEqualStrings(";", T.commentPrefixFor("a.lisp"));
    try testing.expectEqualStrings(";", T.commentPrefixFor("a.clj"));
    try testing.expectEqualStrings("--", T.commentPrefixFor("a.elm"));
    try testing.expectEqualStrings("%", T.commentPrefixFor("a.tex"));
    try testing.expectEqualStrings("//", T.commentPrefixFor("src/x/A.ZIG")); // case does not matter
    try testing.expectEqualStrings("", T.commentPrefixFor("a.md")); // markdown has no line comment
    try testing.expectEqualStrings("", T.commentPrefixFor("a.json")); // and neither has json
    try testing.expectEqualStrings("", T.commentPrefixFor("a.txt"));
    try testing.expectEqualStrings("", T.commentPrefixFor("CMakeLists.txt.bak"));
}

test "describeEntries gives files their size and time, and leaves what cannot be looked at empty" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "five", .data = "12345" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var rt = try Runtime.init(std.testing.allocator, std.testing.io, root, "t", "");
    defer rt.deinit();
    const entries = (try rt.listDir(root)).?;
    defer Runtime.freeListing(std.testing.allocator, entries);
    try std.testing.expectEqual(@as(?u64, null), entries[0].size); // a plain listing does not look
    try rt.describeEntries(root, entries);
    try std.testing.expectEqual(@as(?u64, 5), entries[0].size);
    try std.testing.expect(entries[0].modified.? > 0);
    var gone = [_]DirEntry{.{ .name = @constCast("nothing"), .kind = .file }};
    try rt.describeEntries(root, &gone);
    try std.testing.expectEqual(@as(?u64, null), gone[0].size);
}
