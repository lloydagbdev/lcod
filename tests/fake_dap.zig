//! A debug adapter for the tests, small and predictable. It speaks the order `lldb-dap` does (see `src/dap/session.zig`): `initialize`,
//! then `launch` (answered only after `configurationDone`), `initialized`, breakpoints, `configurationDone`.
//!
//! It "runs" a program that has one line per source line: after `configurationDone` it stops at the first breakpoint it was given (the
//! lowest line of the file it heard of first) with `stopped` (`breakpoint`); `continue` runs to the next breakpoint of that file, or when
//! there is none ends the program (`exited` with code 0, then `terminated`). `next`, `stepIn` and `stepOut` stop at the following line
//! with reason `step` (the frame is `main`, `callee` after a step in); each is answered, then `continued`, then `stopped`. `stackTrace`
//! answers one frame at the current place (asked for more than one level: that frame and `outer`, line 2, of the same file); `threads` lists `main` (1) and `worker` (2); `scopes` are `Locals` (11) and `Registers` (12, expensive); `variables` 11 are `x` and `p` (21, a struct of `a` and `b`), 12 is `rax`; `evaluate` answers `val(<expression>)`, and `bad` is refused with "cannot evaluate"; `disconnect` is answered and ends the adapter. With no breakpoints at all the program
//! ends at once. With `--fail-launch` the `launch` answer is a failure ("cannot launch the program"). Anything else is answered with an
//! empty success. A breakpoint on line 7 is answered `verified: false` and becomes verified with a `breakpoint` event (`changed`) after `configurationDone`;
//! one on line 8 or later has no code: it stays unverified and is never hit. Every breakpoint has the id of its line. A breakpoint with `condition: "false"` is never
//! hit (any other condition is true); one with a `logMessage` is a logpoint: reaching it does not stop, it sends an `output` event (category `console`,
//! `logpoint: <message>`). Requests from the adapter, such as `runInTerminal`, are never sent.
const std = @import("std");
const rpc = @import("rpc");

fn send(gpa: std.mem.Allocator, out: *std.Io.Writer, body: []const u8) !void {
    const framed = try rpc.frame.frame(gpa, body);
    defer gpa.free(framed);
    try out.writeAll(framed);
    try out.flush();
}

fn emit(gpa: std.mem.Allocator, out: *std.Io.Writer, value: anytype) !void {
    const body = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// The first line the fake's program has no code on: a breakpoint there is never verified and never hit.
const no_code_from: u32 = 8;
/// A breakpoint on this line is unverified at first and verified by an event after `configurationDone`.
const late_line: u32 = 7;

/// `lines` is sorted; `quiet[i]` (the condition is `false`) and `logs[i]` (a logpoint's message, owned) go with `lines[i]`.
const Source = struct {
    path: []u8,
    lines: std.ArrayList(u32) = .empty,
    quiet: std.ArrayList(bool) = .empty,
    logs: std.ArrayList(?[]u8) = .empty,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var fail_launch = false;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--fail-launch")) fail_launch = true;
    }

    var framer = rpc.frame.Framer.init(gpa);
    defer framer.deinit();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout.interface;
    var in_buf: [4096]u8 = undefined;
    const stdin = std.Io.File.stdin();

    var seq: i64 = 1000;
    var launch_seq: ?i64 = null;
    var sources: std.ArrayList(Source) = .empty; // in the order they were first set
    var at_path: []const u8 = "";
    var at_line: u32 = 0;
    var at_name: []const u8 = "main";
    var running = false;

    while (true) {
        const got = stdin.readStreaming(io, &.{&in_buf}) catch return;
        if (got == 0) return;
        try framer.push(in_buf[0..got]);
        while (try framer.next()) |body| {
            var parsed = std.json.parseFromSlice(std.json.Value, gpa, body, .{}) catch continue;
            defer parsed.deinit();
            const msg = parsed.value;
            const command = rpc.json.getString(msg, "command") orelse continue;
            const request_seq = rpc.json.getInt(msg, "seq") orelse 0;
            const arguments = rpc.json.get(msg, "arguments") orelse std.json.Value{ .null = {} };

            if (std.mem.eql(u8, command, "initialize")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .supportsConfigurationDoneRequest = true } });
            } else if (std.mem.eql(u8, command, "launch")) {
                launch_seq = request_seq; // answered after configurationDone, as lldb-dap does
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "event", .event = "initialized" });
            } else if (std.mem.eql(u8, command, "setBreakpoints")) {
                const source = rpc.json.get(arguments, "source") orelse continue;
                const path = rpc.json.getString(source, "path") orelse continue;
                var entry: *Source = for (sources.items) |*s| {
                    if (std.mem.eql(u8, s.path, path)) break s;
                } else blk: {
                    try sources.append(gpa, .{ .path = try gpa.dupe(u8, path) });
                    break :blk &sources.items[sources.items.len - 1];
                };
                entry.lines.clearRetainingCapacity();
                entry.quiet.clearRetainingCapacity();
                for (entry.logs.items) |l| if (l) |m| gpa.free(m);
                entry.logs.clearRetainingCapacity();
                if (rpc.json.get(arguments, "breakpoints")) |list| {
                    if (list == .array) {
                        // collected, then sorted together by line
                        const Bp = struct { line: u32, quiet: bool, log: ?[]u8 };
                        var bps: std.ArrayList(Bp) = .empty;
                        defer bps.deinit(gpa);
                        for (list.array.items) |bp| {
                            const line = rpc.json.getInt(bp, "line") orelse continue;
                            const condition = rpc.json.getString(bp, "condition") orelse "";
                            const log = rpc.json.getString(bp, "logMessage");
                            try bps.append(gpa, .{ .line = @intCast(line), .quiet = std.mem.eql(u8, condition, "false"), .log = if (log) |m| try gpa.dupe(u8, m) else null });
                        }
                        std.mem.sort(Bp, bps.items, {}, struct {
                            fn less(_: void, a: Bp, b: Bp) bool {
                                return a.line < b.line;
                            }
                        }.less);
                        for (bps.items) |b| {
                            try entry.lines.append(gpa, b.line);
                            try entry.quiet.append(gpa, b.quiet);
                            try entry.logs.append(gpa, b.log);
                        }
                    }
                }
                const verified = try gpa.alloc(struct { id: u32, verified: bool, line: u32 }, entry.lines.items.len);
                defer gpa.free(verified);
                for (verified, entry.lines.items) |*v, l| v.* = .{ .id = l, .verified = l < late_line, .line = l };
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .breakpoints = verified } });
            } else if (std.mem.eql(u8, command, "configurationDone")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command });
                if (launch_seq) |ls| {
                    if (fail_launch) {
                        try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = ls, .success = false, .command = "launch", .message = "cannot launch the program" });
                        continue;
                    }
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = ls, .success = true, .command = "launch" });
                    launch_seq = null;
                }
                running = true;
                for (sources.items) |src| for (src.lines.items) |l| if (l == late_line) {
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "event", .event = "breakpoint", .body = .{ .reason = "changed", .breakpoint = .{ .id = l, .verified = true, .line = l } } });
                };
                try stopAtNext(gpa, out, &seq, sources.items, &at_path, &at_line, &running, true);
            } else if (std.mem.eql(u8, command, "threads")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .threads = &[_]struct { id: i64, name: []const u8 }{ .{ .id = 1, .name = "main" }, .{ .id = 2, .name = "worker" } } } });
            } else if (std.mem.eql(u8, command, "scopes")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .scopes = &[_]struct { name: []const u8, variablesReference: i64, expensive: bool }{ .{ .name = "Locals", .variablesReference = 11, .expensive = false }, .{ .name = "Registers", .variablesReference = 12, .expensive = true } } } });
            } else if (std.mem.eql(u8, command, "variables")) {
                const Var = struct { name: []const u8, value: []const u8, type: []const u8, variablesReference: i64 };
                const ref = rpc.json.getInt(arguments, "variablesReference") orelse 0;
                const list: []const Var = switch (ref) {
                    11 => &.{ .{ .name = "x", .value = "5", .type = "i32", .variablesReference = 0 }, .{ .name = "p", .value = "{...}", .type = "Point", .variablesReference = 21 } },
                    21 => &.{ .{ .name = "a", .value = "1", .type = "i32", .variablesReference = 0 }, .{ .name = "b", .value = "2", .type = "i32", .variablesReference = 0 } },
                    12 => &.{.{ .name = "rax", .value = "0", .type = "u64", .variablesReference = 0 }},
                    else => &.{},
                };
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .variables = list } });
            } else if (std.mem.eql(u8, command, "evaluate")) {
                const expression = rpc.json.getString(arguments, "expression") orelse "";
                if (std.mem.eql(u8, expression, "bad")) {
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = false, .command = command, .message = "cannot evaluate" });
                } else {
                    const result = try std.fmt.allocPrint(gpa, "val({s})", .{expression});
                    defer gpa.free(result);
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .result = result, .type = "i32", .variablesReference = @as(i64, 0) } });
                }
            } else if (std.mem.eql(u8, command, "stackTrace")) {
                if (!running and at_path.len > 0 and (rpc.json.getInt(arguments, "levels") orelse 1) > 1) {
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .stackFrames = &[_]struct { id: i64, name: []const u8, line: u32, column: u32, source: struct { path: []const u8 } }{
                        .{ .id = 1, .name = at_name, .line = at_line, .column = 1, .source = .{ .path = at_path } },
                        .{ .id = 2, .name = "outer", .line = 2, .column = 1, .source = .{ .path = at_path } },
                    }, .totalFrames = 2 } });
                } else if (running or at_path.len == 0) {
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .stackFrames = &[_]u8{}, .totalFrames = 0 } });
                } else {
                    try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .stackFrames = &[_]struct { id: i64, name: []const u8, line: u32, column: u32, source: struct { path: []const u8 } }{
                        .{ .id = 1, .name = at_name, .line = at_line, .column = 1, .source = .{ .path = at_path } },
                    }, .totalFrames = 1 } });
                }
            } else if (std.mem.eql(u8, command, "continue")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command, .body = .{ .allThreadsContinued = true } });
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "event", .event = "continued", .body = .{ .threadId = 1, .allThreadsContinued = true } });
                running = true;
                try stopAtNext(gpa, out, &seq, sources.items, &at_path, &at_line, &running, false);
            } else if (std.mem.eql(u8, command, "next") or std.mem.eql(u8, command, "stepIn") or std.mem.eql(u8, command, "stepOut")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command });
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "event", .event = "continued", .body = .{ .threadId = 1, .allThreadsContinued = true } });
                at_line += 1;
                at_name = if (std.mem.eql(u8, command, "stepIn")) "callee" else "main";
                running = false;
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "event", .event = "stopped", .body = .{ .reason = "step", .threadId = 1, .allThreadsStopped = true } });
            } else if (std.mem.eql(u8, command, "disconnect")) {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command });
                return;
            } else {
                try emit(gpa, out, .{ .seq = nextSeq(&seq), .type = "response", .request_seq = request_seq, .success = true, .command = command });
            }
        }
    }
}

fn nextSeq(seq: *i64) i64 {
    seq.* += 1;
    return seq.*;
}

/// Stops at the next breakpoint after the current line (the first one when `first`), or ends the program when there is none.
fn stopAtNext(gpa: std.mem.Allocator, out: *std.Io.Writer, seq: *i64, sources: []Source, at_path: *[]const u8, at_line: *u32, running: *bool, first: bool) !void {
    if (sources.len > 0) {
        const s = sources[0]; // the file heard of first
        for (s.lines.items, 0..) |l, i| {
            if (l >= no_code_from) continue;
            if (first or (std.mem.eql(u8, at_path.*, s.path) and l > at_line.*)) {
                if (s.logs.items[i]) |message| { // a logpoint: it says so and the program goes on
                    const text = try std.fmt.allocPrint(gpa, "logpoint: {s}\n", .{message});
                    defer gpa.free(text);
                    try emit(gpa, out, .{ .seq = nextSeq(seq), .type = "event", .event = "output", .body = .{ .category = "console", .output = text } });
                    continue;
                }
                if (s.quiet.items[i]) continue; // its condition is false
                at_path.* = s.path;
                at_line.* = l;
                running.* = false;
                try emit(gpa, out, .{ .seq = nextSeq(seq), .type = "event", .event = "stopped", .body = .{ .reason = "breakpoint", .threadId = 1, .allThreadsStopped = true, .hitBreakpointIds = &[_]u8{} } });
                return;
            }
        }
    }
    running.* = false;
    at_path.* = "";
    try emit(gpa, out, .{ .seq = nextSeq(seq), .type = "event", .event = "output", .body = .{ .category = "stdout", .output = "program finished\n" } });
    try emit(gpa, out, .{ .seq = nextSeq(seq), .type = "event", .event = "exited", .body = .{ .exitCode = 0 } });
    try emit(gpa, out, .{ .seq = nextSeq(seq), .type = "event", .event = "terminated", .body = .{} });
}
