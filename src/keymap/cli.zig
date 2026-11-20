//! The command line both editors share: files to open, `--version`, `--help`, and an option the program does not
//! know. Host code, like the rest of `keymap`: the core has no command line of its own. Parsing is pure (it only
//! allocates the list of files from the allocator it is given), so the tests can drive it without starting an
//! editor; `main` decides what to do with the answer and prints through the writers it owns.
const std = @import("std");
const builtin = @import("builtin");

/// What the command line asks for.
pub const Parsed = union(enum) {
    /// Open these files, in order; none means start with an empty untitled buffer.
    run: []const []const u8,
    /// The terminal editor with no terminal (`--embed`): speak the protocol on stdin and stdout, with these files opened. The desktop editor
    /// has no such mode and reports the option as unknown.
    embed: []const []const u8,
    /// The terminal editor that also listens on a socket (`--listen`), so other programs can read it (`docs/design-listen.md`), with these files opened. The desktop editor has
    /// no listener yet and reports the option as unknown.
    listen: []const []const u8,
    /// Print the version and the target, then exit 0.
    version,
    /// Print the usage, then exit 0.
    help,
    /// An option that starts with `-` and is not one of ours: the host prints it and exits 2.
    unknown: []const u8,
};

/// Parses `argv` (with the program name first). The `.run` list is allocated from `allocator`; the caller frees it.
/// Options are recognized anywhere before `--`; after `--` every argument is a file name, even one that starts with
/// `-`. `--help` and `--version` win as soon as they are seen, and an unknown option wins over the files after it.
pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!Parsed {
    var files: std.ArrayList([]const u8) = .empty;
    errdefer files.deinit(allocator);
    var options = true;
    var embedded = false;
    var listening = false;
    const rest = if (argv.len > 1) argv[1..] else argv[0..0];
    for (rest) |arg| {
        if (options and std.mem.eql(u8, arg, "--")) {
            options = false;
        } else if (options and (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help"))) {
            files.deinit(allocator);
            return .help;
        } else if (options and (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version"))) {
            files.deinit(allocator);
            return .version;
        } else if (options and std.mem.eql(u8, arg, "--embed")) {
            embedded = true;
        } else if (options and std.mem.eql(u8, arg, "--listen")) {
            listening = true;
        } else if (options and arg.len > 1 and arg[0] == '-') {
            files.deinit(allocator);
            return .{ .unknown = arg };
        } else {
            try files.append(allocator, arg);
        }
    }
    // `--embed` is the editor with no terminal and `--listen` one that has a terminal and a socket: they are not combined
    if (embedded and listening) {
        files.deinit(allocator);
        return .{ .unknown = "--listen" };
    }
    const list = try files.toOwnedSlice(allocator);
    return if (embedded) .{ .embed = list } else if (listening) .{ .listen = list } else .{ .run = list };
}

/// `fugon 0.0.1ab` and, on the next line, the target the binary was built for (`linux x86_64`).
pub fn writeVersion(w: *std.Io.Writer, program: []const u8, version: []const u8) std.Io.Writer.Error!void {
    try w.print("{s} {s}\n{s} {s}\n", .{
        program,
        version,
        @tagName(builtin.os.tag),
        @tagName(builtin.cpu.arch),
    });
}

/// A short usage: the program, the files, the options, and the environment variables the editor reads. `env` is the
/// names, in the order they are shown.
pub fn writeUsage(w: *std.Io.Writer, program: []const u8, env: []const []const u8) std.Io.Writer.Error!void {
    try w.print("Usage: {s} [options] [file...]\n", .{program});
    try w.writeAll(
        \\
        \\Options:
        \\  -h, --help       show this help and exit
        \\  -V, --version    show the version and exit
        \\  --embed          run with no terminal: speak the protocol on stdin and stdout
        \\  --listen         also listen on a socket in $XDG_RUNTIME_DIR/fugon, so other programs can read the editor
        \\  --               end the options; the arguments after it are files, even if they start with -
        \\
        \\Files are opened in the editor; with none, it starts with an empty untitled buffer.
        \\
    );
    if (env.len > 0) {
        try w.writeAll("\nEnvironment:\n");
        for (env) |name| try w.print("  {s}\n", .{name});
    }
}

/// The first line of what an unknown option prints, and the hint that points at `--help`.
pub fn writeUnknown(w: *std.Io.Writer, program: []const u8, option: []const u8) std.Io.Writer.Error!void {
    try w.print("{s}: unknown option '{s}'\nTry '{s} --help' for usage.\n", .{ program, option, program });
}

test "the command line: files, help, version, an unknown option, and --" {
    const gpa = std.testing.allocator;

    const files = try parse(gpa, &.{ "fugon", "a.txt", "src/b.zig" });
    defer gpa.free(files.run);
    try std.testing.expectEqual(@as(usize, 2), files.run.len);
    try std.testing.expectEqualStrings("a.txt", files.run[0]);
    try std.testing.expectEqualStrings("src/b.zig", files.run[1]);

    try std.testing.expectEqual(std.meta.Tag(Parsed).help, std.meta.activeTag(try parse(gpa, &.{ "fugon", "--help" })));
    try std.testing.expectEqual(std.meta.Tag(Parsed).help, std.meta.activeTag(try parse(gpa, &.{ "fugon", "a.txt", "-h" })));
    try std.testing.expectEqual(std.meta.Tag(Parsed).version, std.meta.activeTag(try parse(gpa, &.{ "fugon", "--version" })));
    try std.testing.expectEqual(std.meta.Tag(Parsed).version, std.meta.activeTag(try parse(gpa, &.{ "fugon", "-V", "a.txt" })));

    const unknown = try parse(gpa, &.{ "fugon", "a.txt", "-x" });
    try std.testing.expectEqualStrings("-x", unknown.unknown);

    // after `--` an option-looking argument is a file, so a file called `-x` is reachable
    const dashed = try parse(gpa, &.{ "fugon", "--", "-x", "--help" });
    defer gpa.free(dashed.run);
    try std.testing.expectEqual(@as(usize, 2), dashed.run.len);
    try std.testing.expectEqualStrings("-x", dashed.run[0]);
    try std.testing.expectEqualStrings("--help", dashed.run[1]);

    // options may come before or after the files
    const mixed = try parse(gpa, &.{ "fugon", "a.txt", "--", "-b.txt" });
    defer gpa.free(mixed.run);
    try std.testing.expectEqual(@as(usize, 2), mixed.run.len);

    // `--listen` is the same editor with a socket; it is not combined with `--embed`
    const listening = try parse(gpa, &.{ "fugon", "--listen", "a.txt" });
    defer gpa.free(listening.listen);
    try std.testing.expectEqual(@as(usize, 1), listening.listen.len);
    try std.testing.expectEqualStrings("a.txt", listening.listen[0]);
    const both = try parse(gpa, &.{ "fugon", "--embed", "--listen" });
    try std.testing.expectEqualStrings("--listen", both.unknown);
    const after = try parse(gpa, &.{ "fugon", "--", "--listen" }); // after `--` it is a file
    defer gpa.free(after.run);
    try std.testing.expectEqualStrings("--listen", after.run[0]);

    // no argument at all: no files, and the editor starts an empty untitled buffer
    const none = try parse(gpa, &.{"fugon"});
    defer gpa.free(none.run);
    try std.testing.expectEqual(@as(usize, 0), none.run.len);
}

test "the version, usage and unknown-option text" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();

    try writeVersion(&out.writer, "fugon", "0.0.1ab");
    try std.testing.expect(std.mem.startsWith(u8, out.written(), "fugon 0.0.1ab\n"));
    // the target line is the platform the test itself runs on
    var target_buf: [64]u8 = undefined;
    const target = try std.fmt.bufPrint(&target_buf, "{s} {s}\n", .{ @tagName(builtin.os.tag), @tagName(builtin.cpu.arch) });
    try std.testing.expect(std.mem.endsWith(u8, out.written(), target));

    out.clearRetainingCapacity();
    try writeUsage(&out.writer, "fugon", &.{ "FUGON_NO_LSP", "FUGON_TUI_TRACE" });
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Usage: fugon [options] [file...]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "--version") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "FUGON_NO_LSP") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "FUGON_TUI_TRACE") != null);

    out.clearRetainingCapacity();
    try writeUnknown(&out.writer, "fugon", "-x");
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fugon: unknown option '-x'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fugon --help") != null);
}

test "--embed asks for the embedded mode with the files given, anywhere before --, and is listed in the usage" {
    const gpa = std.testing.allocator;
    const a = try parse(gpa, &.{ "fugon", "--embed", "a.txt" });
    defer gpa.free(a.embed);
    try std.testing.expectEqual(@as(usize, 1), a.embed.len);
    try std.testing.expectEqualStrings("a.txt", a.embed[0]);

    const b = try parse(gpa, &.{ "fugon", "a.txt", "b.txt", "--embed" });
    defer gpa.free(b.embed);
    try std.testing.expectEqual(@as(usize, 2), b.embed.len);

    const none = try parse(gpa, &.{ "fugon", "--embed" });
    defer gpa.free(none.embed);
    try std.testing.expectEqual(@as(usize, 0), none.embed.len);

    // after `--` it is a file called --embed; --help still wins
    const dashed = try parse(gpa, &.{ "fugon", "--", "--embed" });
    defer gpa.free(dashed.run);
    try std.testing.expectEqualStrings("--embed", dashed.run[0]);
    try std.testing.expectEqual(std.meta.Tag(Parsed).help, std.meta.activeTag(try parse(gpa, &.{ "fugon", "--embed", "--help" })));

    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeUsage(&w, "fugon", &.{});
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "--embed") != null);
}
