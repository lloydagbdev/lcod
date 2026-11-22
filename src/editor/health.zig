//! What the editor can say about its languages and its outside tools, as data: for the list of languages (`Alt+K l l`) and its health check. The core
//! knows no interface: a host builds the list and the report from these (`src/keymap/languages.zig`). Nothing here starts a process: it is read from the
//! language table (`syntax.table`), the runtime's server table and a look at `PATH` (`Runtime.languageHealth`, `Runtime.toolHealth`).

/// What a language's server is doing in this session.
pub const ServerState = enum {
    /// Servers are off (`FUGON_NO_LSP`).
    disabled,
    /// The language has no server command (SQL, Makefile, ...: highlighting only).
    none,
    /// It has a command, and no file of the language has been opened yet (a server starts when the first one is).
    not_started,
    /// Started, and it answered `initialize`.
    running,
    /// A start was tried and could not be made (not installed), or the server answered `initialize` with an error. Not tried again this session.
    failed,
    /// It was running and went away.
    ended,
};

/// What the server said it can do in its `initialize` answer (`capabilities`); all false until it has answered. A feature is true when the server
/// advertises it (a provider that is `true` or an object, not `false` or missing).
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

/// Where the command to run came from.
pub const CommandSource = enum { table, environment };

/// The longest `said` kept, in bytes (a line cut there).
pub const said_max: usize = 200;

/// One language. Every slice is borrowed: static (the table) or owned by the runtime for as long as it lives; the caller copies what it keeps.
pub const LanguageHealth = struct {
    /// The name to show (`Python`, `C#`, `TypeScript`).
    title: []const u8,
    /// The environment variable that replaces the server (`FUGON_LSP_C_SHARP`).
    variable: []const u8 = "",
    /// The file extensions and names of the language, as the table has them.
    extensions: []const []const u8 = &.{},
    /// The syntax grammar is in this build and its query compiled.
    syntax: bool = true,
    /// The command that starts the server, in force now; empty when the language has none.
    command: []const []const u8 = &.{},
    source: CommandSource = .table,
    /// Whether `command[0]` is a program that can be run (a look at `PATH`, or the path itself); null when there is no command or it cannot be told
    /// (Windows, which tries the extensions when it spawns).
    found: ?bool = null,
    state: ServerState = .none,
    /// Meaningful when `state` is `running`.
    features: Features = .{},
    /// How many open buffers are files of this language.
    open_buffers: usize = 0,
    /// How to install the server, one line; empty for none.
    hint: []const u8 = "",
    /// Where `command[0]` is: the path that would run (a `PATH` entry and the name, or the name itself when it has a slash); empty when it is not known (no command, not found, no `PATH` known, Windows).
    path: []const u8 = "",
    /// How many more programs of that name are behind it on the `PATH` (`rpc.program.whereIs`): a second copy that is not the one that runs, which is how a stale one hides a good one.
    also_on_path: usize = 0,
    /// The first line of what the server wrote on its standard error before it died (`failed` and `ended`), at most `said_max` bytes, control bytes shown as `?`; empty when it said nothing, did
    /// not die, or the system cannot say. It is why a server `failed to start` (`ModuleNotFoundError: No module named 'pyright'`).
    said: []const u8 = "",
};

/// The tools that are not a language's.
pub const ToolHealth = struct {
    /// Servers are on (not `FUGON_NO_LSP`).
    servers_enabled: bool = true,
    debugger_enabled: bool = true,
    /// The debug adapter's command in force (`FUGON_DAP` or the default), empty when there is none.
    debugger_command: []const []const u8 = &.{},
    debugger_found: ?bool = null,
    git_enabled: bool = true,
    git_found: ?bool = null,
};
