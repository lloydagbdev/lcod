//! `fugon-mcp`: lets an agent that speaks MCP (Claude Code, OpenCode) read a running fugon editor. MCP on standard input and output, one JSON message per line; on the other
//! side the socket of an editor started with `fugon --listen` (`docs/design-listen.md`). It is a client of the protocol and nothing else: it links no editor code.
//!
//!   fugon-mcp [--root DIR] [--socket PATH]
//!
//! Which editor: with `--socket`, that socket; otherwise the editor under `$XDG_RUNTIME_DIR/fugon/` whose project root is the working directory (or `--root`), or the closest
//! root above it. The editor is looked for when the first tool is called, so the program starts whether or not one is running, and finds one that is started later.
const std = @import("std");
const build_options = @import("build_options");
const client = @import("client.zig");
const server = @import("server.zig");

test {
    _ = @import("convert.zig");
    _ = @import("discover.zig");
    _ = @import("server_test.zig");
}

/// The longest message accepted on standard input. Requests are small; a line past this is not MCP.
const max_line_bytes: usize = 4 * 1024 * 1024;

pub const Args = union(enum) {
    run: struct { root: ?[]const u8 = null, socket: ?[]const u8 = null },
    version,
    help,
    /// An option that is not ours, or a value that is missing.
    unknown: []const u8,
};

pub fn parseArgs(argv: []const []const u8) Args {
    var root: ?[]const u8 = null;
    var socket: ?[]const u8 = null;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) return .help;
        if (std.mem.eql(u8, a, "-V") or std.mem.eql(u8, a, "--version")) return .version;
        if (std.mem.eql(u8, a, "--root") or std.mem.eql(u8, a, "--socket")) {
            if (i + 1 >= argv.len) return .{ .unknown = a };
            i += 1;
            if (std.mem.eql(u8, a, "--root")) root = argv[i] else socket = argv[i];
            continue;
        }
        return .{ .unknown = a };
    }
    return .{ .run = .{ .root = root, .socket = socket } };
}

const usage =
    \\Usage: fugon-mcp [--root DIR] [--socket PATH]
    \\
    \\An MCP server (standard input and output) that lets an agent read a running fugon
    \\editor: its open buffers with unsaved text, the selection, and the diagnostics.
    \\Start the editor with `fugon --listen file`.
    \\
    \\  --root DIR       use the editor whose project root is DIR or the closest above it
    \\                   (default: the working directory)
    \\  --socket PATH    use this socket, with no search
    \\  -h, --help       show this help and exit
    \\  -V, --version    show the version and exit
    \\
    \\Example, for Claude Code:  claude mcp add fugon -- fugon-mcp
    \\
;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    const parsed = switch (parseArgs(args)) {
        .version => {
            var out = std.Io.File.stdout().writerStreaming(io, &buf);
            try out.interface.print("fugon-mcp {s}\n", .{build_options.version});
            return out.flush();
        },
        .help => {
            var out = std.Io.File.stdout().writerStreaming(io, &buf);
            try out.interface.writeAll(usage);
            return out.flush();
        },
        .unknown => |a| {
            var out = std.Io.File.stderr().writerStreaming(io, &buf);
            try out.interface.print("fugon-mcp: unknown option or missing value: '{s}'\nTry 'fugon-mcp --help' for usage.\n", .{a});
            try out.flush();
            std.process.exit(2);
        },
        .run => |r| r,
    };

    const cwd: []const u8 = parsed.root orelse try std.process.currentPathAlloc(io, init.arena.allocator());
    var live = try client.Live.init(gpa, io, .{
        .socket = parsed.socket,
        .cwd = cwd,
        .runtime_dir = init.environ_map.get("XDG_RUNTIME_DIR"),
    });
    defer live.deinit();
    var srv: server.Server = .{ .gpa = gpa, .backend = live.backend(), .version = build_options.version };

    const stdin = std.Io.File.stdin();
    const stdout = std.Io.File.stdout();
    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(gpa);
    var chunk: [64 * 1024]u8 = undefined;
    while (true) {
        var data = [_][]u8{&chunk};
        const n = stdin.readStreaming(io, &data) catch return;
        if (n == 0) return; // the client closed our input: it is done with us
        try pending.appendSlice(gpa, chunk[0..n]);
        while (std.mem.indexOfScalar(u8, pending.items, '\n')) |end| {
            try answerLine(gpa, io, &srv, stdout, pending.items[0..end]);
            pending.replaceRangeAssumeCapacity(0, end + 1, &.{});
        }
        if (pending.items.len > max_line_bytes) {
            var err = std.Io.File.stderr().writerStreaming(io, &buf);
            try err.interface.writeAll("fugon-mcp: a message is too long\n");
            try err.flush();
            return;
        }
    }
}

fn answerLine(gpa: std.mem.Allocator, io: std.Io, srv: *server.Server, stdout: std.Io.File, line: []const u8) !void {
    const reply = srv.handle(line) catch |e| switch (e) {
        // out of memory, or an answer too large to frame: the request is not answered, so the client is told and does not wait
        else => try gpa.dupe(u8, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32603,\"message\":\"internal error\"}}"),
    };
    const out = reply orelse return;
    defer gpa.free(out);
    try stdout.writeStreamingAll(io, out);
    try stdout.writeStreamingAll(io, "\n");
}

test "the command line: nothing, --root and --socket, help, version, and what is not ours" {
    const run = parseArgs(&.{ "fugon-mcp", "--root", "/work", "--socket", "/s.sock" }).run;
    try std.testing.expectEqualStrings("/work", run.root.?);
    try std.testing.expectEqualStrings("/s.sock", run.socket.?);
    try std.testing.expect(parseArgs(&.{"fugon-mcp"}).run.root == null);
    try std.testing.expect(parseArgs(&.{ "fugon-mcp", "-h" }) == .help);
    try std.testing.expect(parseArgs(&.{ "fugon-mcp", "x", "--version" }) == .unknown); // `x` comes first and is not an option
    try std.testing.expect(parseArgs(&.{ "fugon-mcp", "--version" }) == .version);
    try std.testing.expectEqualStrings("--root", parseArgs(&.{ "fugon-mcp", "--root" }).unknown); // a value is missing
    try std.testing.expectEqualStrings("--bogus", parseArgs(&.{ "fugon-mcp", "--bogus" }).unknown);
}
