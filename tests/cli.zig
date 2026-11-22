//! The command line of the two real programs, run through `std.process.run`: `--version` and `--help` print and exit 0
//! before a terminal or a window is opened, and an unknown option prints to stderr and exits 2. No pseudo-terminal is
//! needed: nothing here reaches the drawing code.
const std = @import("std");
const options = @import("options");

/// Runs the built program at `bin` with `args`. The build gives a path relative to the build runner's directory.
fn run(gpa: std.mem.Allocator, bin: []const u8, args: []const []const u8) !std.process.RunResult {
    const cwd = try std.process.currentPathAlloc(std.testing.io, gpa);
    defer gpa.free(cwd);
    const exe = try std.fs.path.resolveAlloc(gpa, &.{ cwd, bin });
    defer gpa.free(exe);
    var argv: [4][]const u8 = undefined;
    argv[0] = exe;
    @memcpy(argv[1 .. 1 + args.len], args);
    return std.process.run(gpa, std.testing.io, .{ .argv = argv[0 .. 1 + args.len] });
}

fn expectVersion(gpa: std.mem.Allocator, bin: []const u8, program: []const u8) !void {
    const res = try run(gpa, bin, &.{"--version"});
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expect(res.term.success());
    var prefix_buf: [64]u8 = undefined;
    const prefix = try std.fmt.bufPrint(&prefix_buf, "{s} ", .{program});
    try std.testing.expect(std.mem.startsWith(u8, res.stdout, prefix));
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, options.version) != null);
}

fn expectHelp(gpa: std.mem.Allocator, bin: []const u8, program: []const u8, env: []const []const u8) !void {
    const res = try run(gpa, bin, &.{"--help"});
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expect(res.term.success());
    var head: [64]u8 = undefined;
    const usage = try std.fmt.bufPrint(&head, "Usage: {s} [options] [file...]", .{program});
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, usage) != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stdout, "--version") != null);
    for (env) |name| try std.testing.expect(std.mem.indexOf(u8, res.stdout, name) != null);
}

test "the terminal editor prints its version and exits without a terminal" {
    try expectVersion(std.testing.allocator, options.tui_bin, "fugon");
}

test "the terminal editor prints a usage that names the options and its environment" {
    try expectHelp(std.testing.allocator, options.tui_bin, "fugon", &.{
        "FUGON_NO_LSP", "FUGON_NO_DAP", "FUGON_NO_VCS", "FUGON_LSP_ZIG", "FUGON_LSP_C", "FUGON_LSP_JSON", "FUGON_LSP_C_SHARP", "FUGON_LSP_TYPESCRIPT", "FUGON_DAP", "FUGON_TUI_TRACE",
    });
}

test "the desktop editor prints its version and exits without a window" {
    try expectVersion(std.testing.allocator, options.desktop_bin, "fugon-desktop");
}

test "the desktop editor prints a usage that names the options and its environment" {
    try expectHelp(std.testing.allocator, options.desktop_bin, "fugon-desktop", &.{
        "FUGON_NO_LSP", "FUGON_NO_DAP", "FUGON_NO_VCS", "FUGON_LSP_ZIG", "FUGON_LSP_C", "FUGON_LSP_JSON", "FUGON_LSP_C_SHARP", "FUGON_LSP_TYPESCRIPT", "FUGON_DAP",
    });
}

test "an unknown option exits 2 and says so on stderr" {
    const gpa = std.testing.allocator;
    const res = try run(gpa, options.tui_bin, &.{"--no-such-option"});
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try std.testing.expectEqual(@as(u8, 2), res.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "unknown option '--no-such-option'") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.stderr, "fugon --help") != null);
    try std.testing.expectEqualStrings("", res.stdout);
}
