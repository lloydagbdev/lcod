//! The built-in launch configuration of a language, for `debug_start_builtin` and `debug_create_launch`: a program guessed from
//! the project, with the language's tag and a name like `Zig (default)`. Pure: the runtime gives it the root folder's name and a
//! reader for the small file the guess needs (`Cargo.toml`), and it returns a `dap.launch.Config` whose strings live in an arena.
//! Languages with no `debugger` in the language table have no default, and neither has a guess that finds nothing.
const std = @import("std");
const dap = @import("dap");
const syntax = @import("syntax");

/// The most of `Cargo.toml` read for a crate's name. A real one is a few kilobytes; anything larger is not a manifest worth guessing
/// from, and the cap keeps a file the user opened by accident from being read whole.
pub const cargo_max_bytes: usize = 64 * 1024;

/// The runtime's file I/O, as this module needs it: read a small file at the project's root (only `Cargo.toml` today), or null when
/// it is not there or cannot be read. The caller frees the text with `gpa`.
pub const Reader = struct {
    ctx: *const anyopaque,
    read: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8,
};

/// A default configuration and the arena its strings live in (`dap.launch.Config` owns nothing).
pub const Default = struct {
    arena: std.heap.ArenaAllocator,
    config: dap.launch.Config,

    pub fn deinit(self: *Default) void {
        self.arena.deinit();
    }
};

/// The default configuration of `lang`, or null when the language has no debugger in the table or the guess finds nothing:
/// Zig `${workspaceFolder}/zig-out/bin/<root_name>`, Rust `${workspaceFolder}/target/debug/<name>` from `Cargo.toml`'s `[package]`,
/// C and C++ `${workspaceFolder}/a.out`. `root_name` is the root folder's base name. Any bytes in `root_name` and the manifest are fine.
pub fn forLanguage(gpa: std.mem.Allocator, lang: syntax.Lang, root_name: []const u8, reader: Reader) error{OutOfMemory}!?Default {
    const info = syntax.info(lang);
    if (info.debugger == null) return null;
    switch (lang) {
        .zig, .rust, .c, .cpp => {},
        else => return null,
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const program: ?[]const u8 = switch (lang) {
        .zig => try std.fmt.allocPrint(a, "${{workspaceFolder}}/zig-out/bin/{s}", .{root_name}),
        .c, .cpp => try a.dupe(u8, "${workspaceFolder}/a.out"),
        .rust => blk: {
            const text = (try reader.read(reader.ctx, gpa, "Cargo.toml")) orelse break :blk null;
            defer gpa.free(text);
            const name = packageName(text) orelse break :blk null;
            break :blk try std.fmt.allocPrint(a, "${{workspaceFolder}}/target/debug/{s}", .{name});
        },
        else => unreachable,
    };
    const prog = program orelse {
        arena.deinit();
        return null;
    };
    const name = try std.fmt.allocPrint(a, "{s} (default)", .{info.title});
    const language = try a.dupe(u8, @tagName(lang));
    return .{ .arena = arena, .config = .{ .name = name, .language = language, .program = prog } };
}

/// The `name = "..."` of the `[package]` table of a `Cargo.toml`, or null: the first one after the `[package]` line and before the next
/// table's `[`. A dependency's `name` is never reached. Comments are skipped, and a name that is not a simple double-quoted string is
/// not guessed. Any bytes are fine, and text past `cargo_max_bytes` is not looked at.
pub fn packageName(text: []const u8) ?[]const u8 {
    if (text.len > cargo_max_bytes) return null;
    var in_package = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            if (in_package) return null; // the next table begins: [package] had no name
            const header = std.mem.trim(u8, line[0 .. std.mem.indexOfScalar(u8, line, '#') orelse line.len], " \t\r");
            in_package = std.mem.eql(u8, header, "[package]");
            continue;
        }
        if (!in_package) continue;
        if (parseName(line)) |name| return name;
    }
    return null;
}

/// `name = "value"` on one line, as a `Cargo.toml` writes it: the key `name`, optional blanks, `=`, optional blanks, a double-quoted
/// string. Null for any other key, another value, or a string that does not close.
fn parseName(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "name")) return null;
    var i: usize = 4;
    if (i < line.len and line[i] != ' ' and line[i] != '\t' and line[i] != '=') return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '=') return null;
    i += 1;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '"') return null;
    i += 1;
    const start = i;
    while (i < line.len and line[i] != '"') {
        if (line[i] == '\\') return null; // a crate name needs none, and this reader decodes none
        i += 1;
    }
    if (i >= line.len) return null;
    return line[start..i];
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const TestReader = struct {
    text: ?[]const u8,

    fn read(ctx: *const anyopaque, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
        _ = name;
        const self: *const TestReader = @ptrCast(@alignCast(ctx));
        const text = self.text orelse return null;
        return try gpa.dupe(u8, text);
    }

    fn reader(self: *const TestReader) Reader {
        return .{ .ctx = self, .read = read };
    }
};

test "Zig, C and C++: a program guessed from the root, the language's tag and title" {
    var no_files: TestReader = .{ .text = null };
    {
        var d = (try forLanguage(testing.allocator, .zig, "myapp", no_files.reader())).?;
        defer d.deinit();
        try testing.expectEqualStrings("Zig (default)", d.config.name);
        try testing.expectEqualStrings("zig", d.config.language);
        try testing.expectEqualStrings("${workspaceFolder}/zig-out/bin/myapp", d.config.program);
    }
    {
        var d = (try forLanguage(testing.allocator, .c, "myapp", no_files.reader())).?;
        defer d.deinit();
        try testing.expectEqualStrings("C (default)", d.config.name);
        try testing.expectEqualStrings("c", d.config.language);
        try testing.expectEqualStrings("${workspaceFolder}/a.out", d.config.program);
    }
    {
        var d = (try forLanguage(testing.allocator, .cpp, "myapp", no_files.reader())).?;
        defer d.deinit();
        try testing.expectEqualStrings("C++ (default)", d.config.name);
        try testing.expectEqualStrings("cpp", d.config.language);
        try testing.expectEqualStrings("${workspaceFolder}/a.out", d.config.program);
    }
}

test "Rust: the package's own name, never a dependency's" {
    const cargo =
        \\# a manifest
        \\[package]
        \\name = "demo"
        \\version = "0.1.0"
        \\
        \\[dependencies]
        \\name = "not this one"
    ;
    var files: TestReader = .{ .text = cargo };
    var d = (try forLanguage(testing.allocator, .rust, "ignored", files.reader())).?;
    defer d.deinit();
    try testing.expectEqualStrings("Rust (default)", d.config.name);
    try testing.expectEqualStrings("rust", d.config.language);
    try testing.expectEqualStrings("${workspaceFolder}/target/debug/demo", d.config.program);
}

test "Rust: no [package], no name, a missing manifest and no debugger give no default" {
    var files: TestReader = .{ .text = "[dependencies]\nname = \"dep\"\n" };
    try testing.expect(try forLanguage(testing.allocator, .rust, "x", files.reader()) == null);
    var empty: TestReader = .{ .text = "[package]\nversion = \"1\"\n" };
    try testing.expect(try forLanguage(testing.allocator, .rust, "x", empty.reader()) == null);
    var missing: TestReader = .{ .text = null };
    try testing.expect(try forLanguage(testing.allocator, .rust, "x", missing.reader()) == null);
    var no_files: TestReader = .{ .text = null };
    // Python, Go and the rest have no debugger in the table yet.
    try testing.expect(try forLanguage(testing.allocator, .python, "x", no_files.reader()) == null);
    try testing.expect(try forLanguage(testing.allocator, .go, "x", no_files.reader()) == null);
}

test "a package name with blanks, single quotes, comments and any bytes" {
    try testing.expectEqualStrings("a-b_1", packageName("[package]\nname=\"a-b_1\"\n").?);
    try testing.expectEqualStrings("x", packageName("[package] # the crate\n  name   =   \"x\"  # its name\n").?);
    try testing.expect(packageName("[package]\nname = 'x'\n") == null); // a single-quoted string is not guessed
    try testing.expect(packageName("[package]\nname = \"x\n") == null); // does not close
    try testing.expect(packageName("[package]\nnames = \"x\"\n") == null); // another key
    try testing.expect(packageName("[package.metadata]\nname = \"x\"\n") == null);
    // any bytes in, no panic out
    var junk: [512]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(11);
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        prng.random().bytes(&junk);
        _ = packageName(junk[0..prng.random().uintAtMost(usize, junk.len)]);
    }
    // past the cap it is not looked at
    var big: [cargo_max_bytes + 1]u8 = undefined;
    @memset(&big, ' ');
    @memcpy(big[0..20], "[package]\nname = \"x\"");
    try testing.expect(packageName(&big) == null);
}

test "the default leaks nothing on any path" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator) !void {
            var files: TestReader = .{ .text = "[package]\nname = \"demo\"\n" };
            for ([_]syntax.Lang{ .zig, .rust, .c, .cpp, .python }) |lang| {
                if (try forLanguage(gpa, lang, "root", files.reader())) |d| {
                    var def = d;
                    def.deinit();
                }
            }
        }
    }.run, .{});
}
