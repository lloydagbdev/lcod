//! The conversation with a debug adapter, as a state machine with no I/O: messages the adapter sent go in (`receive`), messages to send
//! come out (`takeOutgoing`), and what the debugger is doing (`state`, where the program is stopped, what it printed) can be read. The
//! process and its pipes are `rpc`'s `Transport`; a client (later) joins the two. `session_test.zig` is the specification.
//!
//! The order of the conversation, as `lldb-dap` wants it (and the Debug Adapter Protocol allows):
//!   1. `initialize` is sent first (`begin`).
//!   2. When its response comes, `launch` is sent at once, **without waiting for the launch response**: the adapter answers `launch`
//!      only after `configurationDone`.
//!   3. The adapter then sends the `initialized` event: the breakpoints are sent (`setBreakpoints`, one request per file that has
//!      any), and then `configurationDone`. The program starts to run only now.
//!   4. A `stopped` event (a breakpoint, a step) names a thread; `stackTrace` for one frame asks where; its response is the location.
//!   5. `continue`, `next`, `stepIn` and `stepOut` are sent for that thread; the adapter says `continued` and later `stopped` again.
//!   6. `terminated` or `exited` ends it; the client answers with `disconnect`.
//! Lines are 1-based on the wire and here (`linesStartAt1`).
const std = @import("std");

pub const State = enum {
    /// Nothing started.
    idle,
    /// `initialize` or `launch` is out; the program is not running yet.
    starting,
    running,
    /// Paused at a breakpoint or after a step: `location` says where, once the adapter has answered `stackTrace`.
    stopped,
    /// The program or the adapter is gone, or the launch failed (see `failure`).
    ended,
};

/// What to run. Borrowed: the session copies what it keeps.
pub const Launch = struct {
    program: []const u8,
    args: []const []const u8 = &.{},
    cwd: []const u8,
};

/// Where the program is stopped: the top frame. Owned by the session; valid until the program moves on.
pub const Location = struct {
    /// The source file's path as the adapter gave it; empty when the frame has no source (a system library).
    path: []u8,
    /// 1-based.
    line: usize,
    /// The function, as the adapter names it.
    name: []u8,
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    state: State = .idle,
    /// Where the program is stopped, while `state == .stopped` and the adapter has answered `stackTrace`; null otherwise.
    location: ?Location = null,
    /// How many times a location has been learned: a host compares it with the last one it showed, to know there is a new stop.
    stops: u64 = 0,
    /// Why the program last stopped (`breakpoint`, `step`, ...), copied; empty before the first stop.
    reason: []u8 = &.{},
    /// The program's exit code, when the adapter said (`exited`).
    exit_code: ?i64 = null,
    /// Why starting failed (the adapter's message, copied); empty when it did not.
    failure: []u8 = &.{},

    // Private bookkeeping. An implementation may add fields and helpers; the public ones above and the methods below are the contract.
    next_seq: i64 = 1,
    outbox: std.ArrayList([]u8) = .empty,
    outbox_at: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Session {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *Session) void {
        for (s.outbox.items[s.outbox_at..]) |b| s.gpa.free(b);
        s.outbox.deinit(s.gpa);
        if (s.location) |l| {
            s.gpa.free(l.path);
            s.gpa.free(l.name);
        }
        s.gpa.free(s.reason);
        s.gpa.free(s.failure);
        // TODO: free whatever else the implementation adds
    }

    /// The next message to send (a body, without framing), owned by the caller; null when there is none.
    pub fn takeOutgoing(s: *Session) ?[]u8 {
        if (s.outbox_at >= s.outbox.items.len) {
            s.outbox.clearRetainingCapacity();
            s.outbox_at = 0;
            return null;
        }
        const b = s.outbox.items[s.outbox_at];
        s.outbox_at += 1;
        return b;
    }

    /// Starts the conversation: queues `initialize`, remembers what to launch. State: `starting`.
    pub fn begin(s: *Session, launch: Launch) !void {
        _ = .{ s, launch };
        @panic("TODO");
    }

    /// The breakpoints of one file: all of them, replacing what was set for that file (an empty list clears it). Remembered, and sent when
    /// the adapter is ready for them (at the `initialized` event) or, if it already is, at once.
    pub fn setBreakpoints(s: *Session, path: []const u8, lines: []const u32) !void {
        _ = .{ s, path, lines };
        @panic("TODO");
    }

    /// One message from the adapter (a body, without framing).
    pub fn receive(s: *Session, body: []const u8) !void {
        _ = .{ s, body };
        @panic("TODO");
    }

    /// `continue` for the stopped thread. False, and nothing queued, when the program is not stopped.
    pub fn resumeRun(s: *Session) !bool {
        _ = s;
        @panic("TODO");
    }

    /// `next` (step over a line) for the stopped thread. False when the program is not stopped.
    pub fn stepOver(s: *Session) !bool {
        _ = s;
        @panic("TODO");
    }

    /// `stepIn` for the stopped thread. False when the program is not stopped.
    pub fn stepIn(s: *Session) !bool {
        _ = s;
        @panic("TODO");
    }

    /// `stepOut` for the stopped thread. False when the program is not stopped.
    pub fn stepOut(s: *Session) !bool {
        _ = s;
        @panic("TODO");
    }

    /// Ends the debugging: queues `disconnect` with `terminateDebuggee` and goes to `ended` at once. Nothing when it has not started or
    /// has ended.
    pub fn terminate(s: *Session) !void {
        _ = s;
        @panic("TODO");
    }

    /// The next piece of what the program printed (the adapter's `output` events of category `stdout` and `stderr`), owned by the
    /// caller, oldest first; null when there is none. At most the last 100 pieces are kept.
    pub fn takeOutput(s: *Session) ?[]u8 {
        _ = s;
        @panic("TODO");
    }
};

test {
    _ = @import("session_test.zig");
}
