//! The user's settings file: `settings.zon`, a Zig object literal, in the editor's configuration folder. One file, read once at startup by each
//! interface (`Runtime.loadSettings`); the editor does not watch it. A missing file is the defaults and no message; a file that cannot be
//! read or parsed is the defaults and ONE message that names the first problem (the file is applied whole or not at all, so a typo never
//! leaves half of it in force). An unknown field is an error: a misspelled setting must not pass silently.
//!
//! ```
//! .{
//!     // how wide a tab is, in columns: 1 to 16 (default 4)
//!     .tab_width = 4,
//!     // the terminal editor's syntax colours, as `LCOD_SYNTAX` says them: "quiet", "rich:2", "none"... (default: quiet:1); the
//!     // environment variable wins over the file
//!     .syntax = "rich:1",
//!     // typing an opening bracket or quote also types the closing one (default: true)
//!     .auto_close = true,
//!     // look at the open files on disk now and then and read again the ones that changed; `Alt+K` palette "Toggle disk checks" switches it for the session (default: true)
//!     .disk_checks = true,
//!     // a save first asks the language server to format the file (default: false)
//!     .format_on_save = false,
//!     // a save takes the spaces and tabs off the end of every line (not in Markdown, where two are a line break) (default: false)
//!     .trim_trailing_whitespace = false,
//!     // a save adds the line break a non-empty text lacks at its end (default: false)
//!     .final_newline = false,
//!     // what F5 does when there is no .lcod/launch.zon: ask, create, builtin or off (default: ask)
//!     .launch_default = .ask,
//!     // leader chords of your own: the letters after Alt+K and what they run (an action id, "shell:<name>", or "none")
//!     .bindings = .{ .{ .chord = "xu", .action = "text.upper" } },
//! }
//! ```
//!
//! Where the file is (`pathFrom`): the file `LCOD_CONFIG` names, else `lcod/settings.zon` under `XDG_CONFIG_HOME`, else `~/.config/lcod/settings.zon`
//! (`HOME`), on Windows `lcod\settings.zon` under `APPDATA`. No variable set: no file.
const std = @import("std");
const builtin = @import("builtin");
const zon_guard = @import("dap").zon_guard;

/// The settings. Every field has a default; the file names only what it changes.
pub const Settings = struct {
    /// How wide a tab is, in columns: `tab_width_min` to `tab_width_max`.
    tab_width: u8 = 4,
    /// The terminal editor's syntax style as text (`keymap.SyntaxStyle.parse` reads it; "" is the default). Not checked here: the core does not know styles.
    syntax: []const u8 = "",
    /// Typing an opening bracket or quote types the closing one too (`runtime_autoclose.zig`).
    auto_close: bool = true,
    /// The runtime looks at the open files' disk copies now and then (`Runtime.check`), and the status bar shows a dot while it does. Off: a file changed by another program is
    /// noticed at its next save only. `Command.disk_checks` flips it for the session.
    disk_checks: bool = true,
    /// Saving a file with a language server first formats it (`Command.format`), and writes the file when the formatted text is in (`runtime_lsp.zig`).
    format_on_save: bool = false,
    /// A save first takes the spaces and tabs off the end of every line (`runtime_tidy.zig`); not in Markdown, where two of them are a line break.
    trim_trailing_whitespace: bool = false,
    /// A save first adds the line break a non-empty text lacks at its end (`runtime_tidy.zig`).
    final_newline: bool = false,
    /// The window editor's panes (the terminal's are cells), in pixels: the gap between panes and round the window, a pane's corner radius, its border's width, and
    /// the height of the controls at a pane's top right (`pane_bar.zig`, held between its least and most even when this is outside them).
    /// `pane_gap_max`, `pane_radius_max`, `pane_border_max`, `pane_grab_min` to `pane_grab_max`.
    pane_gap: u8 = 6,
    pane_radius: u8 = 6,
    pane_border: u8 = 1,
    pane_grab: u8 = 14,
    /// How much a pane that does not have the focus is dimmed, in percent (`pane_dim_max`; 0 draws it as it is), and whether the focused pane's border is highlighted (the
    /// other panes' borders are the plain colour).
    pane_dim: u8 = 30,
    pane_focus_border: bool = false,
    /// The window editor's font sizes, in logical pixels, `font_size_min` to `font_size_max`: the buffer views' text (and its gutter, carets and selections) and the shell (the bars, lists, prompts, hover box and
    /// which-key list). The terminal editor reads and ignores them (the terminal owns its font). `Ctrl+=` and `Ctrl+-` change the buffer's for the session only; the file is written by the person.
    font_size: u8 = 13,
    shell_font_size: u8 = 13,
    /// The window editor's theme: `"dark"`, `"light"` or the name of a file `themes/<name>.zon` next to the settings file (`Runtime.themeNames`). The name is checked here only for its shape (no folders, at most
    /// `theme_name_max` bytes, not empty: it names a file); whether it exists is the window's business (a missing one keeps the previous theme and says so). The terminal editor ignores it.
    theme: []const u8 = "dark",
    /// What debugging does when `.lcod/launch.zon` is not there: `ask` (a host opens the launch picker, which offers to create one or to run the language's default), `create` (write the default file and
    /// start it), `builtin` (run the language's default configuration from memory, writing nothing), `off` (say there is no launch file).
    launch_default: LaunchDefault = .ask,
    /// Leader chords of the user's own (`keymap/user_keys.zig` builds the tree and judges each entry: a bad one is reported and skipped, the rest apply). The strings live in the
    /// parse arena. Not checked here beyond their shape: the core does not know the leader's tree.
    bindings: []const Bind = &.{},
};

pub const LaunchDefault = enum { ask, create, builtin, off };

/// One leader chord: the letters pressed after the leader (`"xy"` is Alt+K, x, y) and what they run: a catalog id (`"text.upper"`), `"shell:<name>"` for a shell action,
/// or `"none"` to take a chord of the built-in tree away.
pub const Bind = struct {
    chord: []const u8,
    action: []const u8,
};

pub const tab_width_min: u8 = 1;
/// More than this is not a tab, and the arrays that hold a tab's spaces are this long.
pub const tab_width_max: u8 = 16;

pub const pane_gap_max: u8 = 32;
pub const pane_radius_max: u8 = 32;
pub const pane_border_max: u8 = 8;
pub const pane_grab_min: u8 = 4;
pub const pane_grab_max: u8 = 40;
pub const pane_dim_max: u8 = 80;
pub const theme_name_max: usize = 64;
pub const font_size_min: u8 = 8;
pub const font_size_max: u8 = 48;

/// What the file is called inside the configuration folder.
pub const file_name = "settings.zon";

/// What a new settings file holds: every setting as a comment with its default, so the file parses to the defaults until a line is uncommented.
/// `FileCommand.open_settings` writes it when there is no file. Keep it in step with `Settings` (a test parses it, and parses it with every
/// example line uncommented).
pub const template =
    \\// lcod settings. Uncomment a line to change a setting; the file is read when the editor starts.
    \\.{
    \\    // How wide a tab is, in columns: 1 to 16.
    \\    // .tab_width = 4,
    \\
    \\    // The terminal editor's syntax colours: "quiet", "rich", "none", or a variant: "quiet:1" to "quiet:6", "rich:1" to "rich:6".
    \\    // The LCOD_SYNTAX environment variable wins over this.
    \\    // .syntax = "quiet:1",
    \\
    \\    // Typing an opening bracket or quote also types the closing one.
    \\    // .auto_close = true,
    \\
    \\    // Look at the open files on disk now and then, and read again the ones another program changed (the status bar shows a dot while it is on).
    \\    // .disk_checks = true,
    \\
    \\    // Saving a file first formats it with the language server (when there is one for the file).
    \\    // .format_on_save = false,
    \\
    \\    // Saving a file takes the spaces and tabs off the end of every line (not in Markdown, where two are a line break).
    \\    // .trim_trailing_whitespace = false,
    \\
    \\    // Saving a file adds the line break a non-empty text lacks at its end.
    \\    // .final_newline = false,
    \\
    \\    // What F5 does when there is no .lcod/launch.zon: .ask (open the launch picker), .create (write the default file and
    \\    // start it), .builtin (run the language's default from memory) or .off (say there is none).
    \\    // .launch_default = .ask,
    \\
    \\    // The window editor's panes, in pixels: the gap between panes (0 to 32), a pane's corner radius (0 to 32), its border's width (0 to 8), and how high the
    \\    // bar is that shows at a pane's top when the pointer comes near it, to grab the pane (4 to 40).
    \\    // .pane_gap = 6,
    \\    // .pane_radius = 6,
    \\    // .pane_border = 1,
    \\    // .pane_grab = 14,
    \\
    \\    // How much the panes that do not have the focus are dimmed, in percent (0 to 80), and whether the focused pane's border is highlighted.
    \\    // .pane_dim = 30,
    \\    // .pane_focus_border = false,
    \\
    \\    // The window editor's font sizes, in pixels (8 to 48): the text of the buffers, and the editor's own chrome (bars, lists, prompts). The terminal editor ignores them.
    \\    // .font_size = 13,
    \\    // .shell_font_size = 13,
    \\
    \\    // The window editor's theme: "dark", "light", or the name of a file themes/<name>.zon next to this one. The terminal editor ignores it.
    \\    // .theme = "dark",
    \\
    \\    // Leader chords of your own: a chord is the letters pressed after Alt+K ("xu" is Alt+K, x, u), and an action is a
    \\    // catalog id ("text.upper"), a shell action as "shell:find", or "none" to take a built-in chord away.
    \\    // .bindings = .{ .{ .chord = "xu", .action = "text.upper" } },
    \\}
    \\
;

/// A parsed file. The strings of `settings` live in `arena`.
pub const Parsed = struct {
    arena: std.heap.ArenaAllocator,
    settings: Settings,

    pub fn deinit(p: *Parsed) void {
        p.arena.deinit();
    }
};

pub const Outcome = union(enum) {
    ok: Parsed,
    /// The first problem as one line for the user: "settings.zon:3:5: unknown field" (position first when there is one). Owned: free it with the allocator given to `parse`.
    bad: []u8,
};

/// The longest settings file read: a file of settings and a few dozen key bindings is a few kilobytes; 256 KiB is far more than any real one.
const max_file_bytes: usize = 256 * 1024;

/// Parses `source`, a `settings.zon`. A field that is not named keeps its default. Any problem (syntax, an unknown field, a value of the wrong type, `tab_width` outside
/// `tab_width_min`..`tab_width_max`) is `.bad` with the first problem's message; nothing is applied then. Any bytes in, no panic out (a file that is not UTF-8 is `.bad`).
pub fn parse(gpa: std.mem.Allocator, source: []const u8) error{OutOfMemory}!Outcome {
    if (!std.unicode.utf8ValidateSlice(source)) return .{ .bad = try gpa.dupe(u8, file_name ++ ":1:1: the file is not UTF-8 text") };
    // std.zon recurses on the text's own nesting and overflows the stack: refuse a file that is too long or nests too deep before it sees it (rule 5)
    if (source.len > max_file_bytes) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}:1:1: the file is longer than {d} bytes", .{ file_name, max_file_bytes }) };
    if (zon_guard.nestsTooDeep(source)) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}:1:1: the file nests deeper than {d}", .{ file_name, zon_guard.max_nesting }) };
    // The ZON parser wants a sentinel after the source; the arena holds the values it builds (and the strings in them).
    const z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(z);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(Settings, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = z,
        .diagnostics = &diag,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            // The messages live in the arena, so format ours first, then let the half-built values go.
            const problem = try firstProblem(gpa, source, &diag);
            arena.deinit();
            return .{ .bad = problem };
        },
    };
    if (parsed.tab_width < tab_width_min or parsed.tab_width > tab_width_max) {
        const problem = try std.fmt.allocPrint(gpa, "{s}: tab_width {d} is outside {d} to {d}", .{
            file_name, parsed.tab_width, tab_width_min, tab_width_max,
        });
        arena.deinit();
        return .{ .bad = problem };
    }
    const ranges = [_]struct { name: []const u8, value: u8, lo: u8, hi: u8 }{
        .{ .name = "pane_gap", .value = parsed.pane_gap, .lo = 0, .hi = pane_gap_max },
        .{ .name = "pane_radius", .value = parsed.pane_radius, .lo = 0, .hi = pane_radius_max },
        .{ .name = "pane_border", .value = parsed.pane_border, .lo = 0, .hi = pane_border_max },
        .{ .name = "pane_grab", .value = parsed.pane_grab, .lo = pane_grab_min, .hi = pane_grab_max },
        .{ .name = "pane_dim", .value = parsed.pane_dim, .lo = 0, .hi = pane_dim_max },
        .{ .name = "font_size", .value = parsed.font_size, .lo = font_size_min, .hi = font_size_max },
        .{ .name = "shell_font_size", .value = parsed.shell_font_size, .lo = font_size_min, .hi = font_size_max },
    };
    for (ranges) |r| {
        if (r.value < r.lo or r.value > r.hi) {
            const problem = try std.fmt.allocPrint(gpa, "{s}: {s} {d} is outside {d} to {d}", .{ file_name, r.name, r.value, r.lo, r.hi });
            arena.deinit();
            return .{ .bad = problem };
        }
    }
    if (!themeNameOk(parsed.theme)) {
        var shown_buf: [theme_name_max]u8 = undefined;
        const shown = displayText(&shown_buf, parsed.theme);
        const problem = try std.fmt.allocPrint(gpa, "{s}: theme \"{s}\" is not a file name (empty, a folder, a dot file, a .zon extension, or over {d} bytes)", .{ file_name, shown, theme_name_max });
        arena.deinit();
        return .{ .bad = problem };
    }
    return .{ .ok = .{ .arena = arena, .settings = parsed } };
}

/// Whether `name` can name a theme file: not empty, at most `theme_name_max` bytes, no separator, no `..`, no leading dot
/// and no `.zon` extension (the caller adds that).
fn themeNameOk(name: []const u8) bool {
    if (name.len == 0 or name.len > theme_name_max) return false;
    if (name[0] == '.') return false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return false;
    if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
    if (std.mem.indexOf(u8, name, "..") != null) return false;
    if (std.mem.endsWith(u8, name, ".zon")) return false;
    return true;
}

/// `text` cut to the buffer's length, with control bytes shown as `?`, so a message stays one line.
fn displayText(buf: []u8, text: []const u8) []const u8 {
    const n = @min(buf.len, text.len);
    for (text[0..n], 0..) |b, i| buf[i] = if (b < 0x20 or b == 0x7f) '?' else b;
    return buf[0..n];
}

/// The first diagnostic error as one line, "settings.zon:3:5: ...". A wrong value is named by its field, since the parser's message ("expected type
/// 'bool'") does not say which field it was about. The parser's `msg` strings live in the arena given to it, so this must run before that arena is freed.
fn firstProblem(gpa: std.mem.Allocator, source: []const u8, diag: *const std.zon.parse.Diagnostics) error{OutOfMemory}![]u8 {
    if (diag.errors.len == 0) return std.fmt.allocPrint(gpa, "{s}: cannot parse the file", .{file_name});
    const e = diag.errors[0];
    if (fieldBefore(source, e.loc.line, e.loc.column)) |field| {
        if (std.mem.indexOf(u8, e.msg, field) == null)
            return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, field, e.msg });
    }
    return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, e.msg });
}

/// How far back from a bad value the field it belongs to is looked for. A settings file is a short list of `.name = value`; a value nested deeper than this
/// in one object is not worth the scan, and the bound keeps a pathological file from making the message quadratic.
const field_scan_limit = 4096;

/// The name of the field whose `=` is before the byte at `line`/`column` (the parser's 0-based position), if any: `.auto_close` for the `1` in
/// `.{ .auto_close = 1 }`. Null when there is no such field on the way back.
fn fieldBefore(source: []const u8, line: usize, column: usize) ?[]const u8 {
    var start: usize = 0;
    var l: usize = 0;
    while (l < line) : (l += 1) {
        const nl = std.mem.indexOfScalar(u8, source[start..], '\n') orelse return null;
        start += nl + 1;
    }
    const end = @min(start + column, source.len);
    const from = if (end > field_scan_limit) @max(end - field_scan_limit, start) else start;
    var i = end;
    while (i > from) {
        i -= 1;
        if (source[i] != '.') continue;
        const name_start = i + 1;
        var j = name_start;
        while (j < end and (std.ascii.isAlphanumeric(source[j]) or source[j] == '_')) j += 1;
        if (j == name_start) continue;
        var k = j;
        while (k < end and (source[k] == ' ' or source[k] == '\t')) k += 1;
        if (k < end and source[k] == '=' and (k + 1 >= end or source[k + 1] != '=')) return source[name_start..j];
    }
    return null;
}

/// Where the settings file is, from the environment (see the module comment), or null when the environment says nowhere. Owned: free it with `gpa`.
pub fn pathFrom(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
    // An empty variable counts as not set: a shell that exports it with nothing is not pointing anywhere.
    if (env.get("LCOD_CONFIG")) |path| {
        if (path.len > 0) return try gpa.dupe(u8, path);
    }
    if (env.get("XDG_CONFIG_HOME")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(gpa, &.{ dir, "lcod", file_name });
    }
    if (builtin.os.tag == .windows) {
        if (env.get("APPDATA")) |dir| {
            if (dir.len > 0) return try std.fs.path.join(gpa, &.{ dir, "lcod", file_name });
        }
        return null;
    }
    if (env.get("HOME")) |home| {
        if (home.len > 0) return try std.fs.path.join(gpa, &.{ home, ".config", "lcod", file_name });
    }
    return null;
}

const testing = std.testing;

fn expectOk(source: []const u8) !Parsed {
    const out = try parse(testing.allocator, source);
    switch (out) {
        .ok => |p| return p,
        .bad => |m| {
            defer testing.allocator.free(m);
            std.debug.print("expected ok, got: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    }
}

/// `source` is refused, and the message contains `needle`.
fn expectBad(source: []const u8, needle: []const u8) !void {
    const out = try parse(testing.allocator, source);
    switch (out) {
        .ok => |p| {
            var q = p;
            q.deinit();
            return error.TestExpectedError;
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            if (std.mem.indexOf(u8, m, needle) == null) {
                std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ m, needle });
                return error.TestExpectedMessage;
            }
            try testing.expect(std.mem.indexOfScalar(u8, m, '\n') == null); // one line
        },
    }
}

test "an empty object is the defaults" {
    var p = try expectOk(".{}");
    defer p.deinit();
    try testing.expectEqual(@as(u8, 4), p.settings.tab_width);
    try testing.expectEqualStrings("", p.settings.syntax);
    try testing.expect(p.settings.auto_close);
    try testing.expect(p.settings.disk_checks);
}

test "disk checks can be switched off in the file" {
    var p = try expectOk(".{ .disk_checks = false }");
    defer p.deinit();
    try testing.expect(!p.settings.disk_checks);
    try expectBad(".{ .disk_checks = 1 }", "disk_checks");
}

test "every field, with comments and a trailing comma" {
    var p = try expectOk(
        \\// my settings
        \\.{
        \\    .tab_width = 2, // narrow
        \\    .syntax = "rich:3",
        \\    .auto_close = false,
        \\}
    );
    defer p.deinit();
    try testing.expectEqual(@as(u8, 2), p.settings.tab_width);
    try testing.expectEqualStrings("rich:3", p.settings.syntax);
    try testing.expect(!p.settings.auto_close);
}

test "a field that is not named keeps its default" {
    var p = try expectOk(".{ .auto_close = false }");
    defer p.deinit();
    try testing.expectEqual(@as(u8, 4), p.settings.tab_width);
    try testing.expect(!p.settings.auto_close);
}

test "the limits of the tab width are in, one past each is out" {
    var lo = try expectOk(".{ .tab_width = 1 }");
    lo.deinit();
    var hi = try expectOk(".{ .tab_width = 16 }");
    hi.deinit();
    try expectBad(".{ .tab_width = 0 }", "tab_width");
    try expectBad(".{ .tab_width = 17 }", "tab_width");
    try expectBad(".{ .tab_width = 300 }", "tab_width");
    try expectBad(".{ .tab_width = -1 }", "tab_width");
}

test "an unknown field, a wrong type and bad syntax are refused with a message that says where" {
    try expectBad(".{ .tab_witdh = 2 }", "tab_witdh"); // the typo is named
    try expectBad(".{ .tab_width = \"2\" }", "1:"); // a position: line 1
    try expectBad(".{ .auto_close = 1 }", "auto_close");
    try expectBad(".{\n    .syntax = 5,\n}", "2:"); // line 2
    try expectBad(".{ .tab_width = ", "1:");
    try expectBad("", "settings"); // an empty file is not an object
    try expectBad("not zon at all", "settings");
    try expectBad(".{ .tab_width = 2 } trailing", "settings");
}

test "bytes that are not text are refused, not a crash" {
    try expectBad("\xff\xfe\x00.{}", "settings");
    try expectBad(".{ .syntax = \"\xff\" }", "settings");
}

test "nothing leaks on the way out of a parse, ok or bad" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            for ([_][]const u8{ ".{ .syntax = \"rich:2\", .tab_width = 3 }", ".{ .nope = 1 }" }) |src| {
                var out = try parse(gpa, src);
                switch (out) {
                    .ok => |*p| p.deinit(),
                    .bad => |m| gpa.free(m),
                }
            }
        }
    }.run, .{});
}

fn envWith(pairs: []const [2][]const u8) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(testing.allocator);
    errdefer env.deinit();
    for (pairs) |p| try env.put(p[0], p[1]);
    return env;
}

fn expectPath(pairs: []const [2][]const u8, want: ?[]const u8) !void {
    var env = try envWith(pairs);
    defer env.deinit();
    const got = try pathFrom(testing.allocator, &env);
    defer if (got) |g| testing.allocator.free(g);
    if (want) |w| {
        try testing.expect(got != null);
        try testing.expectEqualStrings(w, got.?);
    } else try testing.expect(got == null);
}

test "the file is where LCOD_CONFIG says, else under XDG_CONFIG_HOME, else under ~/.config" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectPath(&.{ .{ "LCOD_CONFIG", "/x/mine.zon" }, .{ "XDG_CONFIG_HOME", "/xdg" }, .{ "HOME", "/home/u" } }, "/x/mine.zon");
    try expectPath(&.{ .{ "XDG_CONFIG_HOME", "/xdg" }, .{ "HOME", "/home/u" } }, "/xdg/lcod/settings.zon");
    try expectPath(&.{.{ "HOME", "/home/u" }}, "/home/u/.config/lcod/settings.zon");
    try expectPath(&.{}, null);
    // empty values count as not set
    try expectPath(&.{ .{ "LCOD_CONFIG", "" }, .{ "XDG_CONFIG_HOME", "" }, .{ "HOME", "/home/u" } }, "/home/u/.config/lcod/settings.zon");
    try expectPath(&.{ .{ "XDG_CONFIG_HOME", "" }, .{ "HOME", "" } }, null);
}

test "the template parses to the defaults" {
    const out = try parse(std.testing.allocator, template);
    var parsed = switch (out) {
        .ok => |p| p,
        .bad => |m| {
            defer std.testing.allocator.free(m);
            std.debug.print("{s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    defer parsed.deinit();
    const d: Settings = .{};
    try std.testing.expectEqual(d.tab_width, parsed.settings.tab_width);
    try std.testing.expectEqualStrings(d.syntax, parsed.settings.syntax);
    try std.testing.expectEqual(d.auto_close, parsed.settings.auto_close);
}

test "the template's examples are real settings: uncommented, each parses, and every field of Settings has one" {
    var uncommented: std.ArrayList(u8) = .empty;
    defer uncommented.deinit(std.testing.allocator);
    var it = std.mem.splitScalar(u8, template, '\n');
    while (it.next()) |line| {
        const marker = "    // .";
        if (std.mem.startsWith(u8, line, marker)) {
            try uncommented.appendSlice(std.testing.allocator, "    .");
            try uncommented.appendSlice(std.testing.allocator, line[marker.len..]);
        } else try uncommented.appendSlice(std.testing.allocator, line);
        try uncommented.append(std.testing.allocator, '\n');
    }
    const out = try parse(std.testing.allocator, uncommented.items);
    var parsed = switch (out) {
        .ok => |p| p,
        .bad => |m| {
            defer std.testing.allocator.free(m);
            std.debug.print("{s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
    defer parsed.deinit();
    try std.testing.expectEqual(@as(u8, 4), parsed.settings.tab_width);
    try std.testing.expectEqualStrings("quiet:1", parsed.settings.syntax);
    try std.testing.expect(parsed.settings.auto_close);
    inline for (@typeInfo(Settings).@"struct".field_names) |name| {
        try std.testing.expect(std.mem.indexOf(u8, template, "// ." ++ name ++ " =") != null);
    }
}

test "format_on_save is a setting that is off at first" {
    var d = try expectOk(".{}");
    defer d.deinit();
    try testing.expect(!d.settings.format_on_save);
    var p = try expectOk(".{ .format_on_save = true }");
    defer p.deinit();
    try testing.expect(p.settings.format_on_save);
}

test "trim_trailing_whitespace is a setting that is off at first" {
    var d = try expectOk(".{}");
    defer d.deinit();
    try testing.expect(!d.settings.trim_trailing_whitespace);
    var p = try expectOk(".{ .trim_trailing_whitespace = true }");
    defer p.deinit();
    try testing.expect(p.settings.trim_trailing_whitespace);
    try expectBad(".{ .trim_trailing_whitespace = 1 }", "trim_trailing_whitespace");
}

test "final_newline is a setting that is off at first" {
    var d = try expectOk(".{}");
    defer d.deinit();
    try testing.expect(!d.settings.final_newline);
    var p = try expectOk(".{ .final_newline = true }");
    defer p.deinit();
    try testing.expect(p.settings.final_newline);
    try expectBad(".{ .final_newline = 1 }", "final_newline");
}

test "bindings: none at first, a list of chords and actions is read, a wrong shape is refused naming the file" {
    var d = try expectOk(".{}");
    defer d.deinit();
    try testing.expectEqual(@as(usize, 0), d.settings.bindings.len);
    var p = try expectOk(".{ .bindings = .{ .{ .chord = \"xt\", .action = \"edit.toggle_comment\" }, .{ .chord = \"xu\", .action = \"none\" } } }");
    defer p.deinit();
    try testing.expectEqual(@as(usize, 2), p.settings.bindings.len);
    try testing.expectEqualStrings("xt", p.settings.bindings[0].chord);
    try testing.expectEqualStrings("edit.toggle_comment", p.settings.bindings[0].action);
    try testing.expectEqualStrings("none", p.settings.bindings[1].action);
    try expectBad(".{ .bindings = 3 }", "settings.zon");
    try expectBad(".{ .bindings = .{ .{ .chord = \"x\" } } }", "settings.zon"); // an entry without an action
    try expectBad(".{ .bindings = .{ .{ .chord = \"x\", .action = \"a\", .key = 1 } } }", "settings.zon"); // an unknown field of an entry
}

test "the pane settings: defaults, values, and the ranges" {
    var p = try expectOk(".{}");
    defer p.deinit();
    try testing.expectEqual(@as(u8, 6), p.settings.pane_gap);
    try testing.expectEqual(@as(u8, 6), p.settings.pane_radius);
    try testing.expectEqual(@as(u8, 1), p.settings.pane_border);
    try testing.expectEqual(@as(u8, 14), p.settings.pane_grab);
    var q = try expectOk(".{ .pane_gap = 0, .pane_radius = 12, .pane_border = 2, .pane_grab = 20 }");
    defer q.deinit();
    try testing.expectEqual(@as(u8, 0), q.settings.pane_gap);
    try testing.expectEqual(@as(u8, 12), q.settings.pane_radius);
    try testing.expectEqual(@as(u8, 2), q.settings.pane_border);
    try testing.expectEqual(@as(u8, 20), q.settings.pane_grab);
    try expectBad(".{ .pane_gap = 33 }", "pane_gap");
    try expectBad(".{ .pane_radius = 33 }", "pane_radius");
    try expectBad(".{ .pane_border = 9 }", "pane_border");
    try expectBad(".{ .pane_grab = 3 }", "pane_grab");
    try expectBad(".{ .pane_grab = 41 }", "pane_grab");
}

test "the focus settings: unfocused panes are dimmed at first, and the focused border is off" {
    var p = try expectOk(".{}");
    defer p.deinit();
    try testing.expectEqual(@as(u8, 30), p.settings.pane_dim);
    try testing.expect(!p.settings.pane_focus_border);
    var q = try expectOk(".{ .pane_dim = 0, .pane_focus_border = true }");
    defer q.deinit();
    try testing.expectEqual(@as(u8, 0), q.settings.pane_dim);
    try testing.expect(q.settings.pane_focus_border);
    try expectBad(".{ .pane_dim = 81 }", "pane_dim");
}

test "a settings file that is huge or nests very deep is bad, not a crash" {
    const gpa = testing.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    try deep.appendNTimes(gpa, '{', 100_000);
    const r = try parse(gpa, deep.items);
    switch (r) {
        .ok => |*o| {
            var ok = o.*;
            ok.arena.deinit();
            return error.TestUnexpectedResult;
        },
        .bad => |m| {
            defer gpa.free(m);
            try testing.expect(std.mem.startsWith(u8, m, "settings.zon:"));
            try testing.expect(std.mem.indexOf(u8, m, "nests deeper") != null or std.mem.indexOf(u8, m, "longer than") != null);
        },
    }
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(gpa);
    try wide.appendSlice(gpa, ".{ .syntax = \"");
    try wide.appendNTimes(gpa, 'a', 300_000);
    try wide.appendSlice(gpa, "\" }");
    switch (try parse(gpa, wide.items)) {
        .ok => |*o| {
            var ok = o.*;
            ok.arena.deinit();
            return error.TestUnexpectedResult;
        },
        .bad => |m| {
            defer gpa.free(m);
            try testing.expect(std.mem.indexOf(u8, m, "longer than") != null);
        },
    }
}

test "launch_default: four values, ask is the default, a wrong one is named" {
    const gpa = std.testing.allocator;
    for ([_]struct { []const u8, LaunchDefault }{ .{ "ask", .ask }, .{ "create", .create }, .{ "builtin", .builtin }, .{ "off", .off } }) |c| {
        const text = try std.fmt.allocPrint(gpa, ".{{ .launch_default = .{s} }}", .{c[0]});
        defer gpa.free(text);
        var out = try parse(gpa, text);
        switch (out) {
            .ok => |*ok| {
                defer ok.deinit();
                try std.testing.expectEqual(c[1], ok.settings.launch_default);
            },
            .bad => |m| {
                gpa.free(m);
                return error.TestUnexpectedResult;
            },
        }
    }
    var none = try parse(gpa, ".{}");
    switch (none) {
        .ok => |*ok| {
            defer ok.deinit();
            try std.testing.expectEqual(LaunchDefault.ask, ok.settings.launch_default);
        },
        .bad => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    }
    switch (try parse(gpa, ".{ .launch_default = .sometimes }")) {
        .ok => |*ok| {
            var o = ok.*;
            o.deinit();
            return error.TestUnexpectedResult;
        },
        .bad => |m| {
            defer gpa.free(m);
            try std.testing.expect(std.mem.indexOf(u8, m, "launch_default") != null or std.mem.indexOf(u8, m, "sometimes") != null);
        },
    }
}

test "font sizes: two settings, 13 by default, 8 to 48, a wrong one is named" {
    const gpa = std.testing.allocator;
    var d = try parse(gpa, ".{}");
    switch (d) {
        .ok => |*ok| {
            defer ok.deinit();
            try std.testing.expectEqual(@as(u8, 13), ok.settings.font_size);
            try std.testing.expectEqual(@as(u8, 13), ok.settings.shell_font_size);
        },
        .bad => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    }
    var o = try parse(gpa, ".{ .font_size = 20, .shell_font_size = 11 }");
    switch (o) {
        .ok => |*ok| {
            defer ok.deinit();
            try std.testing.expectEqual(@as(u8, 20), ok.settings.font_size);
            try std.testing.expectEqual(@as(u8, 11), ok.settings.shell_font_size);
        },
        .bad => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    }
    for ([_][]const u8{ ".{ .font_size = 7 }", ".{ .font_size = 49 }", ".{ .shell_font_size = 0 }", ".{ .shell_font_size = 200 }" }) |text| {
        switch (try parse(gpa, text)) {
            .ok => |*ok| {
                var k = ok.*;
                k.deinit();
                std.debug.print("accepted: {s}\n", .{text});
                return error.TestUnexpectedResult;
            },
            .bad => |m| {
                defer gpa.free(m);
                try std.testing.expect(std.mem.indexOf(u8, m, "font_size") != null);
                try std.testing.expect(std.mem.indexOf(u8, m, "8 to 48") != null);
            },
        }
    }
}

test "theme: a name, dark by default; a name that is not a file name is bad and the field is named" {
    const gpa = std.testing.allocator;
    var d = try parse(gpa, ".{}");
    switch (d) {
        .ok => |*ok| {
            defer ok.deinit();
            try std.testing.expectEqualStrings("dark", ok.settings.theme);
        },
        .bad => |m| {
            gpa.free(m);
            return error.TestUnexpectedResult;
        },
    }
    for ([_][]const u8{ "light", "solarized", "my theme-2" }) |name| {
        const text = try std.fmt.allocPrint(gpa, ".{{ .theme = \"{s}\" }}", .{name});
        defer gpa.free(text);
        var o = try parse(gpa, text);
        switch (o) {
            .ok => |*ok| {
                defer ok.deinit();
                try std.testing.expectEqualStrings(name, ok.settings.theme);
            },
            .bad => |m| {
                gpa.free(m);
                return error.TestUnexpectedResult;
            },
        }
    }
    for ([_][]const u8{ ".{ .theme = \"\" }", ".{ .theme = \"../x\" }", ".{ .theme = \"a/b\" }", ".{ .theme = \"a\\\\b\" }", ".{ .theme = \"..\" }", ".{ .theme = \"a.zon\" }" }) |text| {
        switch (try parse(gpa, text)) {
            .ok => |*ok| {
                var k = ok.*;
                k.deinit();
                std.debug.print("accepted: {s}\n", .{text});
                return error.TestUnexpectedResult;
            },
            .bad => |m| {
                defer gpa.free(m);
                try std.testing.expect(std.mem.indexOf(u8, m, "theme") != null);
            },
        }
    }
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(gpa);
    try long.appendSlice(gpa, ".{ .theme = \"");
    try long.appendNTimes(gpa, 'a', theme_name_max + 1);
    try long.appendSlice(gpa, "\" }");
    switch (try parse(gpa, long.items)) {
        .ok => |*ok| {
            var k = ok.*;
            k.deinit();
            return error.TestUnexpectedResult;
        },
        .bad => |m| gpa.free(m),
    }
}
