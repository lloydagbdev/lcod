//! One debug adapter process and the conversation with it: a `Transport` (the process and its pipes) and a `Session` (the
//! protocol), joined. Driven from the caller's thread: `update` does one non-blocking round and returns at once, so a host calls it on
//! its tick (the same shape as the language-server client).
const std = @import("std");
const rpc = @import("rpc");
const session_mod = @import("session.zig");

pub const Transport = rpc.Transport;
pub const Session = session_mod.Session;

/// What a debug adapter does that another protocol does not: nothing when the conversation opens (the host says what to
/// launch), a `disconnect` when it closes, and nothing when its stream breaks.
const Hooks = struct {
    pub fn open(session: *Session, gpa: std.mem.Allocator, cwd: []const u8) !void {
        _ = session;
        _ = gpa;
        _ = cwd;
    }

    /// An adapter that is running is asked to let the program go.
    pub fn close(session: *Session) void {
        if (session.state != .idle and session.state != .ended) session.terminate() catch {};
    }

    /// A broken stream leaves the adapter gone. This hook does nothing; `Client.gone` says so (and `serviceDap` checks it).
    pub fn broke(session: *Session) void {
        _ = session;
    }
};

pub const Client = rpc.Client(Session, Hooks);
