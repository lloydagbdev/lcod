//! Ported from the author's fcod (`src/services/dap/launch.zig`), with the file at `.fugon/launch.json`.
//! dap/launch: `.fugon/launch.json` in the workspace, in the VS Code shape. v1 reads the first configuration only, and
//! replaces `${workspaceFolder}` in its paths. Pure: the caller reads the file.
const std = @import("std");
const rpc = @import("rpc");

const Value = std.json.Value;

pub const Error = error{ BadJson, NoConfiguration, NoProgram };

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
