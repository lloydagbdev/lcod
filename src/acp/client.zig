//! One agent process and the conversation with it: `rpc.Client` over the ACP `Session`. The process is the editor's child (spawned from
//! the agent table when first used); messages are one JSON object per line. Driven from the caller's thread: `update` does one
//! non-blocking round and returns at once.
const std = @import("std");
const rpc = @import("rpc");
const session_mod = @import("session.zig");

pub const Session = session_mod.Session;

/// What an agent needs at its edges: nothing is sent when the conversation opens (the caller says `begin` with its own options, and
/// `newSession` with its workspace, once the agent answered), nothing is said when it closes (ACP has no shutdown message: the process is
/// ended), and a stream that broke is a dead session.
const Hooks = struct {
    pub fn open(session: *Session, gpa: std.mem.Allocator, root: []const u8) !void {
        _ = session;
        _ = gpa;
        _ = root;
    }

    pub fn close(session: *Session) void {
        _ = session;
    }

    pub fn broke(session: *Session) void {
        session.broke();
    }
};

pub const Client = rpc.Client(Session, Hooks);
