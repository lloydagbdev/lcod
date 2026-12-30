//! The built-in launch configuration of a language, for `debug_start_builtin` and `debug_create_launch`: a program guessed from
//! the project, with the language's tag and a name like `Zig (default)`. Pure: the runtime gives it the root folder's name and a
//! reader for the small file the guess needs (`Cargo.toml`, a `.csproj`), and it returns a `dap.launch.Config` whose strings live in an arena.
//! Languages with no `debugger` in the language table have no default, and neither has a guess that finds nothing.
const std = @import("std");
const dap = @import("dap");
const syntax = @import("syntax");

/// The most of a `Cargo.toml` or a `.csproj` read for a program's name. A real one is a few kilobytes; anything larger is not a manifest worth guessing
/// from, and the cap keeps a file the user opened by accident from being read whole.
pub const cargo_max_bytes: usize = 64 * 1024;

/// The runtime's file I/O, as this module needs it: read a small file by its path from the root, or null when
/// it is not there or cannot be read. The caller frees the text with `gpa`.
pub const Reader = struct {
    ctx: *const anyopaque,
    read: *const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8,
    /// The name of the file in the folder `dir` (relative to the root, "" for the root) that ends in `suffix`: null when there is none,
    /// an empty name when there are several. The caller frees it with `gpa`.
    only: ?*const fn (ctx: *const anyopaque, gpa: std.mem.Allocator, dir: []const u8, suffix: []const u8) error{OutOfMemory}!?[]u8 = null,
    /// The current buffer's file, relative to the root; empty when it has none or is not under the root.
    file: []const u8 = "",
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
/// C and C++ `${workspaceFolder}/a.out`, C# `bin/Debug/<framework>/<assembly>.dll` of the `.csproj` nearest above the current file, run in
/// that project's folder (`csharp`), Python the current file (`${file}`). `root_name` is the root folder's base name. Any bytes in `root_name` and the manifest are fine.
pub fn forLanguage(gpa: std.mem.Allocator, lang: syntax.Lang, root_name: []const u8, reader: Reader) error{OutOfMemory}!?Default {
    const info = syntax.info(lang);
    if (info.debugger == null) return null;
    switch (lang) {
        .zig, .rust, .c, .cpp, .c_sharp, .python => {},
        else => return null,
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var cwd: []const u8 = "";
    const program: ?[]const u8 = switch (lang) {
        .zig => try std.fmt.allocPrint(a, "${{workspaceFolder}}/zig-out/bin/{s}", .{root_name}),
        .c, .cpp => try a.dupe(u8, "${workspaceFolder}/a.out"),
        .python => try a.dupe(u8, "${file}"),
        .rust => blk: {
            const text = (try reader.read(reader.ctx, gpa, "Cargo.toml")) orelse break :blk null;
            defer gpa.free(text);
            const name = packageName(text) orelse break :blk null;
            break :blk try std.fmt.allocPrint(a, "${{workspaceFolder}}/target/debug/{s}", .{name});
        },
        .c_sharp => if (try csharp(gpa, a, reader)) |built| blk: {
            cwd = built.cwd;
            break :blk built.program;
        } else null,
        else => unreachable,
    };
    const prog = program orelse {
        arena.deinit();
        return null;
    };
    const name = try std.fmt.allocPrint(a, "{s} (default)", .{info.title});
    const language = try a.dupe(u8, @tagName(lang));
    return .{ .arena = arena, .config = .{ .name = name, .language = language, .program = prog, .cwd = cwd } };
}

const Built = struct { program: []const u8, cwd: []const u8 };

/// What `dotnet build` makes of the project of `reader.file`: the `.csproj` of the nearest folder above the file that has any. Null for
/// no file, no project, several in that folder, a project that is not a program, and a value this does not understand. Strings in `a`.
fn csharp(gpa: std.mem.Allocator, a: std.mem.Allocator, reader: Reader) error{OutOfMemory}!?Built {
    const only = reader.only orelse return null;
    if (reader.file.len == 0) return null;
    var dir = std.fs.path.dirname(reader.file) orelse "";
    const name = while (true) {
        if (try only(reader.ctx, gpa, dir, ".csproj")) |n| break n;
        if (dir.len == 0) return null;
        dir = std.fs.path.dirname(dir) orelse "";
    };
    defer gpa.free(name);
    if (name.len == 0) return null;

    const path = if (dir.len == 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    const raw = (try reader.read(reader.ctx, gpa, path)) orelse return null;
    defer gpa.free(raw);
    if (raw.len > cargo_max_bytes) return null;
    const text = try withoutComments(a, raw);

    const runs = if (element(text, "OutputType")) |kind|
        std.ascii.eqlIgnoreCase(kind, "Exe") or std.ascii.eqlIgnoreCase(kind, "WinExe")
    else // these two kits make programs without being told to
        std.mem.indexOf(u8, text, "\"Microsoft.NET.Sdk.Web\"") != null or std.mem.indexOf(u8, text, "\"Microsoft.NET.Sdk.Worker\"") != null;
    if (!runs) return null;

    var framework = element(text, "TargetFramework") orelse element(text, "TargetFrameworks") orelse return null;
    framework = std.mem.trim(u8, framework[0 .. std.mem.indexOfScalar(u8, framework, ';') orelse framework.len], " \t\r\n");
    const assembly = element(text, "AssemblyName") orelse std.fs.path.stem(name);
    for ([_][]const u8{ framework, assembly }) |part| {
        // an MSBuild property or a path is not guessed
        if (part.len == 0 or std.mem.indexOfAny(u8, part, "$/\\") != null) return null;
    }

    const cwd = if (dir.len == 0) try a.dupe(u8, "${workspaceFolder}") else try std.fmt.allocPrint(a, "${{workspaceFolder}}/{s}", .{dir});
    return .{ .program = try std.fmt.allocPrint(a, "{s}/bin/Debug/{s}/{s}.dll", .{ cwd, framework, assembly }), .cwd = cwd };
}

/// `xml` with its comments taken out; one that does not close takes the rest.
fn withoutComments(a: std.mem.Allocator, xml: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rest = xml;
    while (std.mem.indexOf(u8, rest, "<!--")) |start| {
        try out.appendSlice(a, rest[0..start]);
        const end = std.mem.indexOfPos(u8, rest, start + 4, "-->") orelse return out.items;
        rest = rest[end + 3 ..];
    }
    try out.appendSlice(a, rest);
    return out.items;
}

/// The trimmed text of the first `<tag>...</tag>`, or null. An element with attributes (a `Condition`) is not read.
fn element(xml: []const u8, comptime tag: []const u8) ?[]const u8 {
    const open = "<" ++ tag ++ ">";
    const start = (std.mem.indexOf(u8, xml, open) orelse return null) + open.len;
    const end = std.mem.indexOfPos(u8, xml, start, "</" ++ tag ++ ">") orelse return null;
    return std.mem.trim(u8, xml[start..end], " \t\r\n");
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

test "Python: the program is the current file" {
    var no_files: TestReader = .{ .text = null };
    var d = (try forLanguage(testing.allocator, .python, "x", no_files.reader())).?;
    defer d.deinit();
    try testing.expectEqualStrings("Python (default)", d.config.name);
    try testing.expectEqualStrings("python", d.config.language);
    try testing.expectEqualStrings("${file}", d.config.program);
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
    // Go and the rest have no debugger in the table yet.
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
            const tree: Tree = .{ .files = &.{.{ "App/App.csproj", exe_project }} };
            if (try forLanguage(gpa, .c_sharp, "root", tree.reader("App/P.cs"))) |d| {
                var def = d;
                def.deinit();
            }
            for ([_]syntax.Lang{ .zig, .rust, .c, .cpp, .python }) |lang| {
                if (try forLanguage(gpa, lang, "root", files.reader())) |d| {
                    var def = d;
                    def.deinit();
                }
            }
        }
    }.run, .{});
}

/// A tree of files by their path from the root.
const Tree = struct {
    files: []const [2][]const u8,

    fn read(ctx: *const anyopaque, gpa: std.mem.Allocator, name: []const u8) error{OutOfMemory}!?[]u8 {
        const self: *const Tree = @ptrCast(@alignCast(ctx));
        for (self.files) |f| if (std.mem.eql(u8, f[0], name)) return try gpa.dupe(u8, f[1]);
        return null;
    }

    fn only(ctx: *const anyopaque, gpa: std.mem.Allocator, dir: []const u8, suffix: []const u8) error{OutOfMemory}!?[]u8 {
        const self: *const Tree = @ptrCast(@alignCast(ctx));
        var found: ?[]const u8 = null;
        for (self.files) |f| {
            if (!std.mem.eql(u8, std.fs.path.dirname(f[0]) orelse "", dir) or !std.mem.endsWith(u8, f[0], suffix)) continue;
            if (found != null) return try gpa.dupe(u8, "");
            found = std.fs.path.basename(f[0]);
        }
        return if (found) |n| try gpa.dupe(u8, n) else null;
    }

    fn reader(self: *const Tree, file: []const u8) Reader {
        return .{ .ctx = self, .read = Tree.read, .only = Tree.only, .file = file };
    }
};

const exe_project = "<Project Sdk=\"Microsoft.NET.Sdk\">\r\n <PropertyGroup>\r\n  <OutputType>Exe</OutputType>\r\n  <TargetFramework>net10.0</TargetFramework>\r\n </PropertyGroup>\r\n</Project>\r\n";

fn expectCSharp(files: []const [2][]const u8, file: []const u8, program: []const u8, cwd: []const u8) !void {
    const tree: Tree = .{ .files = files };
    var d = (try forLanguage(testing.allocator, .c_sharp, "root", tree.reader(file))) orelse return error.NoDefault;
    defer d.deinit();
    try testing.expectEqualStrings("C# (default)", d.config.name);
    try testing.expectEqualStrings("c_sharp", d.config.language);
    try testing.expectEqualStrings(program, d.config.program);
    try testing.expectEqualStrings(cwd, d.config.cwd);
}

fn expectNoCSharp(files: []const [2][]const u8, file: []const u8) !void {
    const tree: Tree = .{ .files = files };
    var d = (try forLanguage(testing.allocator, .c_sharp, "root", tree.reader(file))) orelse return;
    d.deinit();
    return error.UnexpectedDefault;
}

test "C#: the built dll of the project nearest above the file, run in the project's folder" {
    const files = [_][2][]const u8{.{ "App/App.csproj", exe_project }};
    try expectCSharp(&files, "App/Program.cs", "${workspaceFolder}/App/bin/Debug/net10.0/App.dll", "${workspaceFolder}/App");
    try expectCSharp(&files, "App/Deep/Er/A.cs", "${workspaceFolder}/App/bin/Debug/net10.0/App.dll", "${workspaceFolder}/App");
    const at_root = [_][2][]const u8{.{ "Tool.csproj", exe_project }};
    try expectCSharp(&at_root, "Program.cs", "${workspaceFolder}/bin/Debug/net10.0/Tool.dll", "${workspaceFolder}");
}

test "C#: AssemblyName, the first of TargetFrameworks, a web project, and comments" {
    const files = [_][2][]const u8{.{ "a.csproj", "<Project Sdk=\"Microsoft.NET.Sdk.Web\"><PropertyGroup><!-- <AssemblyName>Old</AssemblyName> --><AssemblyName> Server </AssemblyName><TargetFrameworks>net9.0;net10.0</TargetFrameworks></PropertyGroup></Project>" }};
    try expectCSharp(&files, "P.cs", "${workspaceFolder}/bin/Debug/net9.0/Server.dll", "${workspaceFolder}");
}

test "C#: a library, two projects in one folder, no project, no file and an unknown value give no default" {
    const library = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>";
    // the nearest project decides: a library under a program does not fall through to it
    try expectNoCSharp(&.{ .{ "App.csproj", exe_project }, .{ "Lib/Lib.csproj", library } }, "Lib/A.cs");
    try expectNoCSharp(&.{ .{ "a.csproj", exe_project }, .{ "b.csproj", exe_project } }, "P.cs");
    // two in a folder settle it too: the program above is not theirs
    try expectNoCSharp(&.{ .{ "App.csproj", exe_project }, .{ "Sub/a.csproj", exe_project }, .{ "Sub/b.csproj", exe_project } }, "Sub/P.cs");
    try expectNoCSharp(&.{.{ "App/App.csproj", exe_project }}, "Other/P.cs");
    try expectNoCSharp(&.{.{ "App.csproj", exe_project }}, "");
    try expectNoCSharp(&.{.{ "a.csproj", "<Project><OutputType>Exe</OutputType></Project>" }}, "P.cs");
    try expectNoCSharp(&.{.{ "a.csproj", "<Project><OutputType>Exe</OutputType><TargetFramework>$(Tfm)</TargetFramework></Project>" }}, "P.cs");
    try expectNoCSharp(&.{.{ "a.csproj", "<Project><OutputType>Exe</OutputType><TargetFramework>net10.0</TargetFramework><AssemblyName>../x</AssemblyName></Project>" }}, "P.cs");
    try expectNoCSharp(&.{.{ "a.csproj", "<OutputType>Exe</OutputType><TargetFramework>net10.0" }}, "P.cs");
}

test "C#: any bytes for a project, no panic and no leak" {
    var junk: [512]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(12);
    const pieces = [_][]const u8{ "<!--", "-->", "<OutputType>", "Exe", "</OutputType>", "<TargetFramework>", "</TargetFramework>", "<AssemblyName>", ";", "$(", "/" };
    for (0..600) |_| {
        var len: usize = 0;
        // half noise, half the parser's own words, so it gets past the first test of the text
        while (len < 400) {
            if (prng.random().boolean()) {
                const piece = pieces[prng.random().uintLessThan(usize, pieces.len)];
                @memcpy(junk[len..][0..piece.len], piece);
                len += piece.len;
            } else {
                junk[len] = prng.random().int(u8);
                len += 1;
            }
        }
        const tree: Tree = .{ .files = &.{.{ "a.csproj", junk[0..len] }} };
        if (try forLanguage(testing.allocator, .c_sharp, "root", tree.reader("P.cs"))) |d| {
            var def = d;
            def.deinit();
        }
    }
}
