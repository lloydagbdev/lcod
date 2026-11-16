//! One debug adapter process and the conversation with it: a `Transport` (the process and its pipes) and a `Session` (the
//! protocol), joined. Driven from the caller's thread: `update` does one non-blocking round and returns at once, so a host calls it on
//! its tick (the same shape as the language-server client).
const std = @import("std");
const rpc = @import("rpc");
const session_mod = @import("session.zig");

pub const Transport = rpc.Transport;
pub const Session = session_mod.Session;

pub const Client = struct {
    gpa: std.mem.Allocator,
    transport: Transport,
    session: Session,
    /// The adapter's process ended or its stream broke.
    gone: bool = false,

    /// Starts `argv` with `cwd` as its working directory. Fails when the program is not there; nothing is started then.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, cwd: []const u8, environ: ?*const std.process.Environ.Map) !*Client {
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        c.* = .{ .gpa = gpa, .transport = try Transport.start(gpa, io, argv, cwd, environ), .session = Session.init(gpa) };
        return c;
    }

    /// Asks the adapter to leave (when the session is not over), lets the request out, and ends the process.
    pub fn deinit(c: *Client) void {
        const gpa = c.gpa;
        if (c.session.state != .idle and c.session.state != .ended) c.session.terminate() catch {};
        c.flush();
        c.transport.deinit(); // kills the process: an adapter that did not leave on its own is gone now
        c.session.deinit();
        gpa.destroy(c);
    }

    fn flush(c: *Client) void {
        while (c.session.takeOutgoing()) |body| {
            defer c.gpa.free(body);
            c.transport.send(body) catch return;
        }
        c.transport.pump();
    }

    /// One round: what the adapter sent is handled, and what is queued to send goes out. Never blocks.
    pub fn update(c: *Client) void {
        c.transport.pump();
        while (true) {
            const body = c.transport.next() catch {
                c.gone = true;
                return;
            } orelse break;
            c.session.receive(body) catch {}; // out of memory loses a message, not the session
        }
        c.flush();
        if (c.transport.eof) c.gone = true;
    }

    /// Sends what the session has queued now, without reading (after a command that queued something).
    pub fn push(c: *Client) void {
        c.flush();
    }
};
