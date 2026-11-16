//! One language server process and the conversation with it: a `Transport` (the process and its pipes) and a `Session` (the
//! protocol), joined. Driven from the caller's thread: `update` does one non-blocking round (write what the pipe takes, read
//! what is there, handle each message, queue the answers) and returns at once, so a host calls it on its tick.
const std = @import("std");
const rpc = @import("rpc");
const session_mod = @import("session.zig");
const proto = @import("proto.zig");

pub const Transport = rpc.Transport;
pub const Session = session_mod.Session;

/// What a language server does that another protocol does not: it is told the workspace when the conversation opens, it is
/// asked to leave when it closes, and it is marked dead when its stream breaks.
const Hooks = struct {
    /// The workspace root (a directory) is the root URI of the handshake.
    pub fn open(session: *Session, gpa: std.mem.Allocator, root: []const u8) !void {
        const uri = try proto.pathToUri(gpa, root);
        defer gpa.free(uri);
        try session.begin(uri);
    }

    /// A server that is up is asked to leave.
    pub fn close(session: *Session) void {
        session.shutdown() catch {};
    }

    /// A server whose stream broke will not answer anything: it is dead.
    pub fn broke(session: *Session) void {
        session.state = .dead;
    }
};

pub const Client = rpc.Client(Session, Hooks);
