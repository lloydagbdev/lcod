//! One language server process and the conversation with it: a `Transport` (the process and its pipes) and a `Session` (the
//! protocol), joined. Driven from the caller's thread: `update` does one non-blocking round (write what the pipe takes, read
//! what is there, handle each message, queue the answers) and returns at once, so a host calls it on its tick.
const std = @import("std");
const transport_mod = @import("transport.zig");
const session_mod = @import("session.zig");
const proto = @import("proto.zig");

pub const Transport = transport_mod.Transport;
pub const Session = session_mod.Session;

pub const Client = struct {
    gpa: std.mem.Allocator,
    transport: Transport,
    session: Session,

    /// Starts `argv` with `root` (an absolute directory) as its working directory and workspace. Fails when the program is not
    /// there; the process is then not started.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8, root: []const u8, environ: ?*const std.process.Environ.Map) !*Client {
        const c = try gpa.create(Client);
        errdefer gpa.destroy(c);
        c.* = .{ .gpa = gpa, .transport = try Transport.start(gpa, io, argv, root, environ), .session = Session.init(gpa) };
        errdefer c.transport.deinit();
        errdefer c.session.deinit();
        const uri = try proto.pathToUri(gpa, root);
        defer gpa.free(uri);
        try c.session.begin(uri);
        return c;
    }

    /// Asks the server to leave, gives it a moment to hear, and ends the process.
    pub fn deinit(c: *Client) void {
        const gpa = c.gpa;
        c.session.shutdown() catch {};
        c.flush();
        c.transport.deinit(); // kills the process: a server that did not leave on its own is gone now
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

    /// One round: what the server sent is handled, and what is queued to send goes out. Never blocks.
    pub fn update(c: *Client) void {
        c.transport.pump();
        while (true) {
            const body = c.transport.next() catch {
                c.session.state = .dead; // a header that is not one: nothing more can be read
                return;
            } orelse break;
            c.session.receive(body) catch {}; // out of memory loses a message, not the session
        }
        c.flush();
        if (c.transport.eof) c.session.state = .dead;
    }

    pub fn ready(c: *const Client) bool {
        return c.session.state == .ready;
    }

    pub fn dead(c: *const Client) bool {
        return c.session.state == .dead;
    }
};
