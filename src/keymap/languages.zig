//! The words of the list of languages (`Alt+K l l`) and of its health check, built from the core's data (`editor.LanguageHealth`, `editor.ToolHealth`) and nothing
//! else, so both hosts say the same things. Pure: no runtime, no drawing. The list and its menu are in `ui.zig` and `row_actions.zig`.
const std = @import("std");
const editor = @import("editor");

pub const Health = editor.LanguageHealth;

/// How a line of the report looks: `ok` is a good thing found, `warn` something missing that the editor lives without, `bad` something that should
/// work and does not, `info` a plain fact.
pub const Tone = enum { ok, warn, bad, info };

pub const Line = struct { tone: Tone, text: []const u8 };

/// The row of a language in the list: its title, two spaces, what its server is doing, and (when buffers use it) two spaces and `{n} open`.
/// What the server is doing: `servers off`, `highlighting only` (no command), and otherwise the program's name (`command[0]`), a colon and a state:
/// `not found` (not started, not on PATH), `found` (not started, on PATH; `found == null` counts as found), `running`, `failed to start`, `stopped`.
/// Examples: `Python  pyright-langserver: running  2 open`, `Rust  rust-analyzer: not found`, `SQL  highlighting only`, `Zig  servers off`. Allocated from `frame`.
pub fn rowText(frame: std.mem.Allocator, h: Health) ![]const u8 {
    _ = frame;
    _ = h;
    @panic("TODO");
}

/// The command as one line (`pyright-langserver --stdio`), words joined by a space; empty when the language has none. Allocated from `frame`.
pub fn commandLine(frame: std.mem.Allocator, h: Health) ![]const u8 {
    _ = frame;
    _ = h;
    @panic("TODO");
}

/// The health check of one language, as lines, in this order (a line is left out when it does not apply); `t` is the tools after it. Texts are exact:
///  1. `syntax: built in` (ok), or `syntax: not in this build` (bad)
///  2. no command: `server: none, highlighting only; {variable} names one` (info). With a command: `server: {commandLine} (from the language table)` or
///     `... (from {variable})` when `source` is `.environment` (info)
///  3. with a command and `found` not null: `{command[0]} is on PATH` (ok) or `{command[0]} is not on PATH` (bad) and, after the bad one and when `hint` is
///     not empty, `install: {hint}` (warn)
///  4. the state: `disabled`: `servers are off ({FUGON_NO_LSP})` as `servers are off (FUGON_NO_LSP)` (warn); `not_started`: `server not started: it starts when a
///     file of this language is opened` (info); `running`: `server running` (ok); `failed`: `server failed to start` (bad); `ended`: `server stopped` (warn);
///     `none`: no line
///  5. only when running: `can: {names}` (ok) with the features that are true, comma and space between, in the order of the fields of `Features` and with
///     these words: completion, hover, definition, references, rename, formatting, range formatting, code actions, symbols, workspace symbols, implementations,
///     type definition; then `cannot: {names}` (warn) with the rest, if any; a server that advertises nothing has only the `cannot:` line, one that advertises everything only `can:`
///  6. the tools, always, last: the debugger: `debugger: off (FUGON_NO_DAP)` (info) when not enabled; else with a command and `debugger_found` true
///     `debugger: {command[0]} is on PATH` (ok), false `debugger: {command[0]} is not on PATH` (warn), null or no command: no line. Then git: `git: off (FUGON_NO_VCS)`
///     (info) when not enabled; else `git: git is on PATH` (ok) when found is true, `git: not on PATH, no branch and no change marks` (warn) when false, no line for null.
/// Allocated from `frame`.
pub fn report(frame: std.mem.Allocator, h: Health, t: editor.ToolHealth) ![]Line {
    _ = frame;
    _ = h;
    _ = t;
    @panic("TODO");
}

// ---------------------------------------------------------------- tests

fn python() Health {
    return .{
        .title = "Python",
        .variable = "FUGON_LSP_PYTHON",
        .command = &.{ "pyright-langserver", "--stdio" },
        .found = true,
        .state = .running,
        .features = .{ .completion = true, .hover = true, .definition = true, .references = true, .symbols = true },
        .open_buffers = 2,
        .hint = "pip install pyright",
    };
}

fn texts(frame: std.mem.Allocator, lines: []const Line) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| try out.print(frame, "{s}|{s}\n", .{ @tagName(l.tone), l.text });
    return out.items;
}

test "rowText: the title, what the server is doing, and how many buffers use it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Python  pyright-langserver: running  2 open", try rowText(a, python()));
    var h = python();
    h.open_buffers = 0;
    h.state = .not_started;
    h.found = false;
    try std.testing.expectEqualStrings("Python  pyright-langserver: not found", try rowText(a, h));
    h.found = true;
    try std.testing.expectEqualStrings("Python  pyright-langserver: found", try rowText(a, h));
    h.found = null; // cannot be told: counts as found
    try std.testing.expectEqualStrings("Python  pyright-langserver: found", try rowText(a, h));
    h.state = .failed;
    h.open_buffers = 1;
    try std.testing.expectEqualStrings("Python  pyright-langserver: failed to start  1 open", try rowText(a, h));
    h.state = .ended;
    h.open_buffers = 0;
    try std.testing.expectEqualStrings("Python  pyright-langserver: stopped", try rowText(a, h));
    h.state = .disabled;
    try std.testing.expectEqualStrings("Python  servers off", try rowText(a, h));
    const sql: Health = .{ .title = "SQL", .variable = "FUGON_LSP_SQL", .state = .none, .open_buffers = 3 };
    try std.testing.expectEqualStrings("SQL  highlighting only  3 open", try rowText(a, sql));
}

test "commandLine joins the words, and is empty for no command" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("pyright-langserver --stdio", try commandLine(a, python()));
    try std.testing.expectEqualStrings("", try commandLine(a, .{ .title = "SQL" }));
}

test "report: a running server with what it can and cannot do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = try report(a, python(), .{ .debugger_command = &.{"lldb-dap"}, .debugger_found = true, .git_found = true });
    try std.testing.expectEqualStrings(
        \\ok|syntax: built in
        \\info|server: pyright-langserver --stdio (from the language table)
        \\ok|pyright-langserver is on PATH
        \\ok|server running
        \\ok|can: completion, hover, definition, references, symbols
        \\warn|cannot: rename, formatting, range formatting, code actions, workspace symbols, implementations, type definition
        \\ok|debugger: lldb-dap is on PATH
        \\ok|git: git is on PATH
        \\
    , try texts(a, lines));
}

test "report: a program that is not installed says so and how to get it; the environment's command says where it came from" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = python();
    h.found = false;
    h.state = .not_started;
    h.source = .environment;
    h.open_buffers = 0;
    const lines = try report(a, h, .{ .debugger_enabled = false, .git_enabled = false });
    try std.testing.expectEqualStrings(
        \\ok|syntax: built in
        \\info|server: pyright-langserver --stdio (from FUGON_LSP_PYTHON)
        \\bad|pyright-langserver is not on PATH
        \\warn|install: pip install pyright
        \\info|server not started: it starts when a file of this language is opened
        \\info|debugger: off (FUGON_NO_DAP)
        \\info|git: off (FUGON_NO_VCS)
        \\
    , try texts(a, lines));
}

test "report: a language with no server says highlighting only, not missing; servers off, failed and stopped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sql: Health = .{ .title = "SQL", .variable = "FUGON_LSP_SQL", .state = .none };
    try std.testing.expectEqualStrings(
        \\ok|syntax: built in
        \\info|server: none, highlighting only; FUGON_LSP_SQL names one
        \\warn|git: not on PATH, no branch and no change marks
        \\
    , try texts(a, try report(a, sql, .{ .debugger_enabled = false, .git_found = false })));

    var h = python();
    h.state = .disabled;
    h.found = null;
    try std.testing.expectEqualStrings(
        \\ok|syntax: built in
        \\info|server: pyright-langserver --stdio (from the language table)
        \\warn|servers are off (FUGON_NO_LSP)
        \\
    , try texts(a, try report(a, h, .{ .debugger_enabled = false, .git_enabled = false })));
    h.state = .failed;
    h.found = true;
    try std.testing.expectEqualStrings(
        \\ok|syntax: built in
        \\info|server: pyright-langserver --stdio (from the language table)
        \\ok|pyright-langserver is on PATH
        \\bad|server failed to start
        \\
    , try texts(a, try report(a, h, .{ .debugger_enabled = false, .git_enabled = false })));
    h.state = .ended;
    h.syntax = false;
    try std.testing.expectEqualStrings(
        \\bad|syntax: not in this build
        \\info|server: pyright-langserver --stdio (from the language table)
        \\ok|pyright-langserver is on PATH
        \\warn|server stopped
        \\
    , try texts(a, try report(a, h, .{ .debugger_enabled = false, .git_enabled = false })));
}

test "report: a server that advertises everything has only a can line; one that advertises nothing only a cannot line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = python();
    h.features = .{
        .completion = true,
        .hover = true,
        .definition = true,
        .references = true,
        .rename = true,
        .formatting = true,
        .range_formatting = true,
        .code_actions = true,
        .symbols = true,
        .workspace_symbols = true,
        .implementations = true,
        .type_definition = true,
    };
    const t: editor.ToolHealth = .{ .debugger_enabled = false, .git_enabled = false };
    const all = try report(a, h, t);
    try std.testing.expectEqualStrings("ok|can: completion, hover, definition, references, rename, formatting, range formatting, code actions, symbols, workspace symbols, implementations, type definition", (try texts(a, all[all.len - 1 .. all.len]))[0.."ok|can: completion, hover, definition, references, rename, formatting, range formatting, code actions, symbols, workspace symbols, implementations, type definition".len]);
    try std.testing.expectEqual(@as(usize, 5), all.len); // syntax, server, on PATH, running, can
    h.features = .{};
    const none = try report(a, h, t);
    try std.testing.expectEqualStrings("warn|cannot: completion, hover, definition, references, rename, formatting, range formatting, code actions, symbols, workspace symbols, implementations, type definition\n", try texts(a, none[none.len - 1 ..]));
}
