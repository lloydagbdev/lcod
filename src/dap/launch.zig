//! Ported from the author's fcod, with the file at `.fugon/launch.json`.
//! dap/launch: `.fugon/launch.json` in the workspace, in the VS Code shape. v1 reads the first configuration only, and
//! replaces `${workspaceFolder}` in its paths. Pure: the caller reads the file.
//!
//! `.fugon/launch.zon` is the file the editor is moving to: several configurations, a `default` and `${...}` variables
//! filled in when one starts (`Config`, `File`, `parseZon`, `render`; the runtime still reads the JSON for now).
const std = @import("std");
const rpc = @import("rpc");

const Value = std.json.Value;

pub const Error = error{ BadJson, NoConfiguration, NoProgram };

/// What a bad `launch.zon` message starts with.
const file_name = "launch.zon";

/// What to run. Every string lives in `arena`.
pub const Launch = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    program: []const u8,
    args: []const []const u8,
    cwd: []const u8,

    pub fn deinit(self: *Launch) void {
        self.arena.deinit();
    }
};

pub fn parse(gpa: std.mem.Allocator, text: []const u8, workspace: []const u8) !Launch {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const tree = std.json.parseFromSliceLeaky(Value, a, text, .{}) catch return error.BadJson;
    const list = rpc.json.get(tree, "configurations") orelse return error.NoConfiguration;
    if (list != .array or list.array.items.len == 0) return error.NoConfiguration;
    const cfg = list.array.items[0];
    const program = rpc.json.getString(cfg, "program") orelse return error.NoProgram;
    var args: std.ArrayList([]const u8) = .empty;
    if (rpc.json.get(cfg, "args")) |arr| {
        if (arr == .array) for (arr.array.items) |x| {
            if (x == .string) try args.append(a, try substitute(a, x.string, workspace));
        };
    }
    // Every arena allocation happens before `arena` is copied into the result:
    // the allocator's context points at this local, so anything allocated after
    // the copy would not be in the returned arena's buffer list (0.17 surfaced
    // this; the same shape leaked on 0.16 under the right evaluation order).
    const name = rpc.json.getString(cfg, "name") orelse "launch";
    const prog = try substitute(a, program, workspace);
    const cwd = try substitute(a, rpc.json.getString(cfg, "cwd") orelse workspace, workspace);
    return .{
        .arena = arena,
        .name = name,
        .program = prog,
        .args = args.items,
        .cwd = cwd,
    };
}

fn substitute(a: std.mem.Allocator, s: []const u8, workspace: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, s, "${workspaceFolder}", workspace);
}

// ---------------------------------------------------------------- `.fugon/launch.zon`

/// One launch configuration as the file has it: no `${...}` filled in yet (`File.resolve` does that). Every string lives in the `File`'s arena.
pub const Config = struct {
    /// What the picker shows; empty when the file gives none.
    name: []const u8 = "",
    /// The language this is for, by the table's tag name (`zig`, `rust`, `c_sharp`); empty for any.
    language: []const u8 = "",
    /// Required. May hold `${workspaceFolder}`, `${file}`, `${fileDirname}` and `${fileBasenameNoExtension}`.
    program: []const u8,
    args: []const []const u8 = &.{},
    /// The working folder; empty means the workspace folder.
    cwd: []const u8 = "",
    /// The debug adapter's command, replacing the language's default (`FUGON_DAP` replaces both); empty for none.
    adapter: []const []const u8 = &.{},
};

/// What `${...}` stands for when a configuration is started: the workspace folder, and the current buffer's file (absolute; empty when it has none).
pub const Vars = struct {
    workspace: []const u8,
    file: []const u8 = "",
};

/// A parsed `launch.zon`.
pub const File = struct {
    arena: std.heap.ArenaAllocator,
    /// The name of the configuration `F5` runs without asking; empty for none. When not empty it names one of `configs`.
    default: []const u8,
    /// At least one.
    configs: []const Config,

    pub fn deinit(self: *File) void {
        self.arena.deinit();
    }

    /// The index of the configuration with this name, or null.
    pub fn indexOf(self: *const File, name: []const u8) ?usize {
        // No configuration is named by the empty name: that is what "no name given" means.
        if (name.len == 0) return null;
        for (self.configs, 0..) |config, i| {
            if (std.mem.eql(u8, config.name, name)) return i;
        }
        return null;
    }

    /// The configuration `index` with the variables filled in (`${workspaceFolder}`, `${file}`, `${fileDirname}`, `${fileBasenameNoExtension}`: in the program, every argument and the
    /// folder; a variable with nothing to stand for (`${file}` when `vars.file` is empty) and any other `${...}` stay as written), as the `Launch` the session begins with:
    /// name (`launch` when the file gives none), program, args, cwd (the workspace folder when the file gives none). Everything in the result's own arena.
    pub fn resolve(self: *const File, gpa: std.mem.Allocator, index: usize, vars: Vars) !Launch {
        const config = self.configs[index];
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        // Every allocation happens before `arena` is copied into the result (see `parse`).
        const name = try a.dupe(u8, if (config.name.len > 0) config.name else "launch");
        const program = try expand(a, config.program, vars);
        var args: std.ArrayList([]const u8) = .empty;
        try args.ensureTotalCapacity(a, config.args.len);
        for (config.args) |arg| args.appendAssumeCapacity(try expand(a, arg, vars));
        const cwd = if (config.cwd.len > 0)
            try expand(a, config.cwd, vars)
        else
            try a.dupe(u8, vars.workspace);
        return .{
            .arena = arena,
            .name = name,
            .program = program,
            .args = args.items,
            .cwd = cwd,
        };
    }
};

/// `s` with the variables `variable` knows filled in from `vars`; everything else, an unknown `${...}` and one with
/// nothing to stand for included, stays as written. One pass: a value is never looked at for variables itself.
fn expand(a: std.mem.Allocator, s: []const u8, vars: Vars) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '$' and i + 1 < s.len and s[i + 1] == '{') {
            if (std.mem.indexOfScalarPos(u8, s, i + 2, '}')) |end| {
                if (variable(s[i + 2 .. end], vars)) |value| {
                    try out.appendSlice(a, value);
                    i = end + 1;
                    continue;
                }
            }
        }
        try out.append(a, s[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

/// What `${name}` stands for, or null when it stays as written (an unknown variable, or `${file}` and its parts when
/// there is no current file).
fn variable(name: []const u8, vars: Vars) ?[]const u8 {
    if (std.mem.eql(u8, name, "workspaceFolder")) return vars.workspace;
    if (vars.file.len == 0) return null;
    if (std.mem.eql(u8, name, "file")) return vars.file;
    if (std.mem.eql(u8, name, "fileDirname")) return std.fs.path.dirname(vars.file) orelse "";
    if (std.mem.eql(u8, name, "fileBasenameNoExtension")) return std.fs.path.stem(vars.file);
    return null;
}

/// The outcome of reading a file: a `File`, or one line saying what is wrong (owned by the caller's allocator), starting with `launch.zon:` and, when the parser knows where, the line and
/// column (`launch.zon:4:9: ...`).
pub const Parsed = union(enum) {
    ok: File,
    bad: []u8,
};

/// The shape `std.zon` reads a `launch.zon` into; `Config` is the configuration itself, whose defaults fill what the
/// file leaves out.
const ZonFile = struct {
    default: []const u8 = "",
    configurations: []const Config = &.{},
};

/// The longest `launch.zon` read: a file listing configurations is a few hundred bytes per configuration, so 64 KiB is
/// far more than any real one. It also keeps `std.zon`'s recursive parser away from a document-sized text: a test hands
/// it 100 000 bytes, and one of 2 000 nested `.{` already overflows the stack (see `max_nesting`).
const max_file_bytes: usize = 64 * 1024;

/// How deep brackets may nest. `std.zig.Ast.parse` (which `std.zon` uses) recurses several frames per level on
/// document-controlled input and overflows the stack at around 2 000 levels; a launch file's deepest is
/// `configurations` of a configuration, two. 64 is far more than the file needs and far less than the parser can take.
const max_nesting: usize = 64;

/// True when the brackets of `text` nest deeper than `max_nesting`. A cheap pass before the real parser, which would
/// recurse (and crash) on such a text. String literals and `//` comments are skipped, so their brackets do not count.
fn nestsTooDeep(text: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '"' => {
                i += 1;
                while (i < text.len) : (i += 1) {
                    if (text[i] == '\\') {
                        // The escaped byte cannot be the closing quote.
                        i += 1;
                        continue;
                    }
                    if (text[i] == '"') break;
                }
            },
            '/' => {
                if (i + 1 < text.len and text[i + 1] == '/') {
                    i += 2;
                    while (i < text.len and text[i] != '\n') i += 1;
                    continue;
                }
            },
            '{', '(', '[' => {
                depth += 1;
                if (depth > max_nesting) return true;
            },
            '}', ')', ']' => {
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
        i += 1;
    }
    return false;
}

/// Reads the text of a `launch.zon`: `.{ .default = "name", .configurations = .{ .{ .name = ..., .language = ..., .program = ..., .args = .{ ... }, .cwd = ..., .adapter = .{ ... } }, ... } }`
/// (comments and trailing commas as in any `.zon`; unknown fields are ignored; `default` is optional). Bad: not valid `.zon` or not this shape, a configuration with no `program`, no
/// configurations (`launch.zon: no configurations`), a `default` that names none (`launch.zon: default "x" is not a configuration`), text that is not valid UTF-8. Any bytes are fine.
pub fn parseZon(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}:1:1: the file is not UTF-8 text", .{file_name}) };
    if (text.len > max_file_bytes) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: the file is longer than {d} bytes", .{ file_name, max_file_bytes }) };
    if (nestsTooDeep(text)) return .{ .bad = try std.fmt.allocPrint(gpa, "{s}: the file nests deeper than {d}", .{ file_name, max_nesting }) };
    // The ZON parser wants a sentinel after the source; the arena holds the values it builds (and the strings in them).
    const z = try gpa.dupeSentinel(u8, text, 0);
    defer gpa.free(z);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ZonFile, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = z,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            // The messages live in the arena, so format ours first, then let the half-built values go.
            const problem = try firstProblem(gpa, text, &diag);
            arena.deinit();
            return .{ .bad = problem };
        },
    };
    if (parsed.configurations.len == 0) {
        const problem = try std.fmt.allocPrint(gpa, "{s}: no configurations", .{file_name});
        arena.deinit();
        return .{ .bad = problem };
    }
    // An escape in the `.zon` can put bytes that are not UTF-8 into a string the source check above cannot see.
    if (utf8Strings(parsed)) |what| {
        const problem = try std.fmt.allocPrint(gpa, "{s}: {s} is not UTF-8 text", .{ file_name, what });
        arena.deinit();
        return .{ .bad = problem };
    }
    var file: File = .{ .arena = arena, .default = parsed.default, .configs = parsed.configurations };
    if (file.default.len > 0 and file.indexOf(file.default) == null) {
        // `file.default` lives in the arena, so the message is formatted before it goes.
        const problem = try std.fmt.allocPrint(gpa, "{s}: default \"{s}\" is not a configuration", .{ file_name, file.default });
        file.arena.deinit();
        return .{ .bad = problem };
    }
    return .{ .ok = file };
}

/// Null when every string of the file is UTF-8, else what the offending one is.
fn utf8Strings(file: ZonFile) ?[]const u8 {
    if (!std.unicode.utf8ValidateSlice(file.default)) return "the default name";
    for (file.configurations) |config| {
        if (!std.unicode.utf8ValidateSlice(config.name)) return "a configuration's name";
        if (!std.unicode.utf8ValidateSlice(config.language)) return "a configuration's language";
        if (!std.unicode.utf8ValidateSlice(config.program)) return "a configuration's program";
        for (config.args) |arg| if (!std.unicode.utf8ValidateSlice(arg)) return "an argument";
        if (!std.unicode.utf8ValidateSlice(config.cwd)) return "a configuration's folder";
        for (config.adapter) |arg| if (!std.unicode.utf8ValidateSlice(arg)) return "an adapter command";
    }
    return null;
}

/// The first diagnostic error as one line, "launch.zon:3:5: ...". A wrong value is named by its field, since the
/// parser's message ("expected type '[]const u8'") does not say which field it was about. The parser's `msg` strings
/// live in the arena given to it, so this must run before that arena is freed.
fn firstProblem(gpa: std.mem.Allocator, source: []const u8, diag: *const std.zon.parse.Diagnostics) error{OutOfMemory}![]u8 {
    if (diag.errors.len == 0) return std.fmt.allocPrint(gpa, "{s}: cannot parse the file", .{file_name});
    const e = diag.errors[0];
    if (fieldBefore(source, e.loc.line, e.loc.column)) |field| {
        if (std.mem.indexOf(u8, e.msg, field) == null)
            return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, field, e.msg });
    }
    return std.fmt.allocPrint(gpa, "{s}:{d}:{d}: {s}", .{ file_name, e.loc.line + 1, e.loc.column + 1, e.msg });
}

/// How far back from a bad value the field it belongs to is looked for. A launch file is a short list of `.name = value`;
/// a value nested deeper than this in one object is not worth the scan, and the bound keeps a pathological file from
/// making the message quadratic.
const field_scan_limit = 4096;

/// The name of the field whose `=` is before the byte at `line`/`column` (the parser's 0-based position), if any:
/// `.program` for the `3` in `.{ .program = 3 }`. Null when there is no such field on the way back.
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

/// The text of a `launch.zon` holding this configuration: a first line comment saying what the file is (`// Launch configurations of the debugger (Alt+K d s).`), then the `.zon`.
/// Strings are escaped as `.zon` wants them, so `parseZon(render(c))` gives `c` back for any bytes that are valid UTF-8. Allocated from `gpa`.
pub fn render(gpa: std.mem.Allocator, config: Config) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    // The allocating writer reports a failed allocation as `error.WriteFailed`; the only failure it can have here is
    // running out of memory.
    try emit(w, "// Launch configurations of the debugger (Alt+K d s).\n");
    try emit(w, ".{\n    .configurations = .{\n        .{");
    if (config.name.len > 0) {
        try emit(w, " .name = ");
        try emitString(w, config.name);
        try emit(w, ",");
    }
    if (config.language.len > 0) {
        try emit(w, " .language = ");
        try emitString(w, config.language);
        try emit(w, ",");
    }
    try emit(w, " .program = ");
    try emitString(w, config.program);
    try emit(w, ",");
    if (config.args.len > 0) {
        try emit(w, " .args = .{ ");
        for (config.args, 0..) |arg, i| {
            if (i > 0) try emit(w, ", ");
            try emitString(w, arg);
        }
        try emit(w, " },");
    }
    if (config.cwd.len > 0) {
        try emit(w, " .cwd = ");
        try emitString(w, config.cwd);
        try emit(w, ",");
    }
    if (config.adapter.len > 0) {
        try emit(w, " .adapter = .{ ");
        for (config.adapter, 0..) |arg, i| {
            if (i > 0) try emit(w, ", ");
            try emitString(w, arg);
        }
        try emit(w, " },");
    }
    try emit(w, " },\n    },\n}\n");
    return try out.toOwnedSlice();
}

/// `bytes` into `w`, with the writer's one failure mapped back to `OutOfMemory`.
fn emit(w: *std.Io.Writer, bytes: []const u8) error{OutOfMemory}!void {
    w.writeAll(bytes) catch return error.OutOfMemory;
}

/// `s` as a `.zon` string literal: quoted, every byte that needs it escaped.
fn emitString(w: *std.Io.Writer, s: []const u8) error{OutOfMemory}!void {
    try emit(w, "\"");
    std.zig.stringEscape(s, w) catch return error.OutOfMemory;
    try emit(w, "\"");
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "the first configuration: its program, arguments and folder, with the workspace folder filled in" {
    const text =
        \\{ "version": "0.2.0", "configurations": [
        \\  { "name": "run", "type": "lldb", "request": "launch",
        \\    "program": "${workspaceFolder}/zig-out/bin/app", "args": ["--frames", "3"], "cwd": "${workspaceFolder}" },
        \\  { "name": "other", "program": "/elsewhere" } ] }
    ;
    var l = try parse(testing.allocator, text, "/work/proj");
    defer l.deinit();
    try testing.expectEqualStrings("run", l.name);
    try testing.expectEqualStrings("/work/proj/zig-out/bin/app", l.program);
    try testing.expectEqual(@as(usize, 2), l.args.len);
    try testing.expectEqualStrings("--frames", l.args[0]);
    try testing.expectEqualStrings("/work/proj", l.cwd);
}

test "a file without a configuration or a program is refused; the folder defaults to the workspace" {
    try testing.expectError(error.NoConfiguration, parse(testing.allocator, "{}", "/w"));
    try testing.expectError(error.NoConfiguration, parse(testing.allocator, "{\"configurations\":[]}", "/w"));
    try testing.expectError(error.NoProgram, parse(testing.allocator, "{\"configurations\":[{\"name\":\"x\"}]}", "/w"));
    try testing.expectError(error.BadJson, parse(testing.allocator, "{", "/w"));
    var l = try parse(testing.allocator, "{\"configurations\":[{\"program\":\"p\"}]}", "/w");
    defer l.deinit();
    try testing.expectEqualStrings("/w", l.cwd);
    try testing.expectEqualStrings("launch", l.name);
}

const sample_zon =
    \\// the debugger's launch configurations
    \\.{
    \\    .default = "main",
    \\    .configurations = .{
    \\        .{ .name = "main", .language = "zig", .program = "${workspaceFolder}/zig-out/bin/app", .args = .{ "--frames", "3" }, .cwd = "${workspaceFolder}" },
    \\        .{ .name = "py", .language = "python", .program = "${file}", .adapter = .{ "python", "-m", "debugpy.adapter" }, .type = "ignored" },
    \\        .{ .program = "${fileDirname}/${fileBasenameNoExtension}", .args = .{ "${file}", "${nothing}" }, },
    \\    },
    \\}
;

test "launch.zon: several configurations, a default, comments, trailing commas, unknown fields ignored" {
    var parsed = try parseZon(testing.allocator, sample_zon);
    switch (parsed) {
        .ok => |*f| {
            defer f.deinit();
            try testing.expectEqualStrings("main", f.default);
            try testing.expectEqual(@as(usize, 3), f.configs.len);
            try testing.expectEqualStrings("main", f.configs[0].name);
            try testing.expectEqualStrings("zig", f.configs[0].language);
            try testing.expectEqual(@as(usize, 2), f.configs[0].args.len);
            try testing.expectEqualStrings("--frames", f.configs[0].args[0]);
            try testing.expectEqualStrings("python", f.configs[1].language);
            try testing.expectEqual(@as(usize, 3), f.configs[1].adapter.len);
            try testing.expectEqualStrings("debugpy.adapter", f.configs[1].adapter[2]);
            try testing.expectEqualStrings("", f.configs[2].name);
            try testing.expectEqual(@as(?usize, 1), f.indexOf("py"));
            try testing.expectEqual(@as(?usize, null), f.indexOf("nothing"));
            try testing.expectEqual(@as(?usize, null), f.indexOf(""));
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            std.debug.print("bad: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    }
}

test "launch.zon: the variables are filled in when a configuration is started" {
    const parsed = try parseZon(testing.allocator, sample_zon);
    var f = switch (parsed) {
        .ok => |f| f,
        .bad => |m| {
            testing.allocator.free(m);
            return error.TestUnexpectedResult;
        },
    };
    defer f.deinit();
    const vars: Vars = .{ .workspace = "/w/p", .file = "/w/p/src/a.zig" };

    var l0 = try f.resolve(testing.allocator, 0, vars);
    defer l0.deinit();
    try testing.expectEqualStrings("main", l0.name);
    try testing.expectEqualStrings("/w/p/zig-out/bin/app", l0.program);
    try testing.expectEqualStrings("/w/p", l0.cwd);
    try testing.expectEqualStrings("--frames", l0.args[0]);

    var l1 = try f.resolve(testing.allocator, 1, vars);
    defer l1.deinit();
    try testing.expectEqualStrings("/w/p/src/a.zig", l1.program);
    try testing.expectEqualStrings("/w/p", l1.cwd); // none given: the workspace folder

    var l2 = try f.resolve(testing.allocator, 2, vars);
    defer l2.deinit();
    try testing.expectEqualStrings("launch", l2.name); // none given
    try testing.expectEqualStrings("/w/p/src/a", l2.program);
    try testing.expectEqualStrings("/w/p/src/a.zig", l2.args[0]);
    try testing.expectEqualStrings("${nothing}", l2.args[1]); // not a variable: as written

    // no current file: `${file}` has nothing to stand for and stays
    var l3 = try f.resolve(testing.allocator, 1, .{ .workspace = "/w/p" });
    defer l3.deinit();
    try testing.expectEqualStrings("${file}", l3.program);
}

fn expectBad(text: []const u8, want_prefix: []const u8, want_in: []const u8) !void {
    const parsed = try parseZon(testing.allocator, text);
    switch (parsed) {
        .ok => |f| {
            var file = f;
            file.deinit();
            std.debug.print("expected a bad file for: {s}\n", .{text});
            return error.TestUnexpectedResult;
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            if (!std.mem.startsWith(u8, m, want_prefix) or std.mem.indexOf(u8, m, want_in) == null or std.mem.indexOfScalar(u8, m, '\n') != null) {
                std.debug.print("message: {s}\n", .{m});
                return error.TestUnexpectedResult;
            }
        },
    }
}

test "launch.zon: a bad file says one line about what is wrong, with its place when the parser knows it" {
    try expectBad("", "launch.zon:", "");
    try expectBad("{ \"configurations\": [] }", "launch.zon:", ""); // JSON is not .zon
    try expectBad(".{ .configurations = .{} }", "launch.zon: no configurations", "");
    try expectBad(".{ .default = \"x\", .configurations = .{ .{ .program = \"p\" } } }", "launch.zon: default \"x\" is not a configuration", "");
    try expectBad(".{ .configurations = .{\n    .{ .name = \"a\" },\n} }", "launch.zon:2:", "program"); // line 2, and the field is named
    try expectBad(".{ .configurations = .{ .{ .program = 3 } } }", "launch.zon:1:", "");
    try expectBad(".{ .default = \"main\" }", "launch.zon:", "");
    try expectBad(".{ .configurations = .{ .{ .program = \"\\xff\" } } }", "launch.zon:", ""); // not valid UTF-8 once the escape is read
}

test "launch.zon: any bytes in, a bad file or a good one out" {
    var junk: [512]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(7);
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        prng.random().bytes(&junk);
        const n = prng.random().uintAtMost(usize, junk.len);
        switch (try parseZon(testing.allocator, junk[0..n])) {
            .ok => |f| {
                var file = f;
                file.deinit();
            },
            .bad => |m| testing.allocator.free(m),
        }
    }
    const deep = try testing.allocator.alloc(u8, 100_000);
    defer testing.allocator.free(deep);
    for (deep, 0..) |*b, k| b.* = if (k < deep.len / 2) (if (k % 2 == 0) @as(u8, '.') else '{') else '.';
    switch (try parseZon(testing.allocator, deep)) {
        .ok => |f| {
            var file = f;
            file.deinit();
        },
        .bad => |m| testing.allocator.free(m),
    }
}

test "launch.zon: render and parse give the configuration back, whatever its strings hold" {
    const c: Config = .{
        .name = "a \"quoted\" name",
        .language = "zig",
        .program = "C:\\path\\to\\app \t with\ttabs and \\n",
        .args = &.{ "--x", "", "é本", "line\nbreak" },
        .cwd = "${workspaceFolder}/sub",
        .adapter = &.{ "lldb-dap", "--flag" },
    };
    const text = try render(testing.allocator, c);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "// "));
    switch (try parseZon(testing.allocator, text)) {
        .ok => |f| {
            var file = f;
            defer file.deinit();
            try testing.expectEqual(@as(usize, 1), file.configs.len);
            const g = file.configs[0];
            try testing.expectEqualStrings(c.name, g.name);
            try testing.expectEqualStrings(c.language, g.language);
            try testing.expectEqualStrings(c.program, g.program);
            try testing.expectEqual(c.args.len, g.args.len);
            for (c.args, g.args) |a, b| try testing.expectEqualStrings(a, b);
            try testing.expectEqualStrings(c.cwd, g.cwd);
            try testing.expectEqual(c.adapter.len, g.adapter.len);
            try testing.expectEqualStrings("", file.default);
        },
        .bad => |m| {
            defer testing.allocator.free(m);
            std.debug.print("render gave a bad file: {s}\n{s}\n", .{ m, text });
            return error.TestUnexpectedResult;
        },
    }
    // the smallest configuration
    const t2 = try render(testing.allocator, .{ .program = "p" });
    defer testing.allocator.free(t2);
    switch (try parseZon(testing.allocator, t2)) {
        .ok => |f| {
            var file = f;
            file.deinit();
        },
        .bad => |m| {
            testing.allocator.free(m);
            return error.TestUnexpectedResult;
        },
    }
}
