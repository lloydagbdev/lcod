//! The user's settings file: `settings.zon`, a Zig object literal, in the editor's configuration folder. One file, read once at startup by each
//! interface (`Runtime.loadSettings`); the editor does not watch it. A missing file is the defaults and no message; a file that cannot be
//! read or parsed is the defaults and ONE message that names the first problem (the file is applied whole or not at all, so a typo never
//! leaves half of it in force). An unknown field is an error: a misspelled setting must not pass silently.
//!
//! ```
//! .{
//!     // how wide a tab is, in columns: 1 to 16 (default 4)
//!     .tab_width = 4,
//!     // the terminal editor's syntax colours, as `FUGON_SYNTAX` says them: "quiet", "rich:2", "none"... (default: quiet:1); the
//!     // environment variable wins over the file
//!     .syntax = "rich:1",
//!     // typing an opening bracket or quote also types the closing one (default: true)
//!     .auto_close = true,
//! }
//! ```
//!
//! Where the file is (`pathFrom`): the file `FUGON_CONFIG` names, else `fugon/settings.zon` under `XDG_CONFIG_HOME`, else `~/.config/fugon/settings.zon`
//! (`HOME`), on Windows `fugon\settings.zon` under `APPDATA`. No variable set: no file.
const std = @import("std");

/// The settings. Every field has a default; the file names only what it changes.
pub const Settings = struct {
    /// How wide a tab is, in columns: `tab_width_min` to `tab_width_max`.
    tab_width: u8 = 4,
    /// The terminal editor's syntax style as text (`keymap.SyntaxStyle.parse` reads it; "" is the default). Not checked here: the core does not know styles.
    syntax: []const u8 = "",
    /// Typing an opening bracket or quote types the closing one too (`runtime_autoclose.zig`).
    auto_close: bool = true,
};

pub const tab_width_min: u8 = 1;
/// More than this is not a tab, and the arrays that hold a tab's spaces are this long.
pub const tab_width_max: u8 = 16;

/// What the file is called inside the configuration folder.
pub const file_name = "settings.zon";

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

/// Parses `source`, a `settings.zon`. A field that is not named keeps its default. Any problem (syntax, an unknown field, a value of the wrong type, `tab_width` outside
/// `tab_width_min`..`tab_width_max`) is `.bad` with the first problem's message; nothing is applied then. Any bytes in, no panic out (a file that is not UTF-8 is `.bad`).
pub fn parse(gpa: std.mem.Allocator, source: []const u8) error{OutOfMemory}!Outcome {
    _ = .{ gpa, source };
    @panic("TODO");
}

/// Where the settings file is, from the environment (see the module comment), or null when the environment says nowhere. Owned: free it with `gpa`.
pub fn pathFrom(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!?[]u8 {
    _ = .{ gpa, env };
    @panic("TODO");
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

test "the file is where FUGON_CONFIG says, else under XDG_CONFIG_HOME, else under ~/.config" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    try expectPath(&.{ .{ "FUGON_CONFIG", "/x/mine.zon" }, .{ "XDG_CONFIG_HOME", "/xdg" }, .{ "HOME", "/home/u" } }, "/x/mine.zon");
    try expectPath(&.{ .{ "XDG_CONFIG_HOME", "/xdg" }, .{ "HOME", "/home/u" } }, "/xdg/fugon/settings.zon");
    try expectPath(&.{.{ "HOME", "/home/u" }}, "/home/u/.config/fugon/settings.zon");
    try expectPath(&.{}, null);
    // empty values count as not set
    try expectPath(&.{ .{ "FUGON_CONFIG", "" }, .{ "XDG_CONFIG_HOME", "" }, .{ "HOME", "/home/u" } }, "/home/u/.config/fugon/settings.zon");
    try expectPath(&.{ .{ "XDG_CONFIG_HOME", "" }, .{ "HOME", "" } }, null);
}
