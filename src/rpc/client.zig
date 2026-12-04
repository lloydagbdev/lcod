//! One protocol process and the conversation with it: a `Transport` (the process and its pipes) and a `Session` (the protocol),
//! joined. Driven from the caller's thread: `update` does one non-blocking round (write what the pipe takes, read what is there,
//! handle each message, queue the answers) and returns at once, so a host calls it on its tick.
//!
//! A language server and a debug adapter are the same shape; what they do not share is in the `Hooks`: the language server is
//! told the workspace when the conversation opens and is asked to leave when it closes, and it is marked dead when its stream
//! breaks; the debug adapter does none of that.
const std = @import("std");
const frame = @import("frame.zig");
const transport_mod = @import("transport.zig");

pub const Transport = transport_mod.Transport;

/// One protocol process and the conversation with it. `Session` is the protocol as a state machine: `init` and `deinit`,
/// `takeOutgoing` (the next body to send, owned by the caller) and `receive` (a body that came in). `Hooks` is a struct of
/// three functions: `open` (the conversation opens), `close` (it closes) and `broke` (the stream broke).
pub fn Client(comptime Session: type, comptime Hooks: type) type {
    return struct {
        gpa: std.mem.Allocator,
        transport: Transport,
        session: Session,
        /// The process ended or its stream broke.
        gone: bool = false,

        /// Starts `argv` with `cwd_or_root` as its working directory (a workspace root for a language server, a directory for a
        /// debug adapter). Fails when the program is not there; the process is then not started.
        pub fn start(
            gpa: std.mem.Allocator,
            io: std.Io,
            argv: []const []const u8,
            cwd_or_root: []const u8,
            environ: ?*const std.process.Environ.Map,
        ) !*@This() {
            // A protocol that is not framed with `Content-Length` says so: `pub const framing: rpc.frame.Mode = .lines;`
            const framing: frame.Mode = if (@hasDecl(Session, "framing")) Session.framing else .content_length;
            const c = try gpa.create(@This());
            errdefer gpa.destroy(c);
            c.* = .{
                .gpa = gpa,
                .transport = try Transport.startWith(gpa, io, argv, cwd_or_root, environ, framing),
                .session = Session.init(gpa),
            };
            errdefer c.transport.deinit();
            errdefer c.session.deinit();
            try Hooks.open(&c.session, gpa, cwd_or_root);
            return c;
        }

        /// Asks the process to leave, tries to let it hear the exit (one non-blocking write), then kills it.
        pub fn deinit(c: *@This()) void {
            const gpa = c.gpa;
            Hooks.close(&c.session);
            c.flush();
            c.transport.deinit(); // kills the process: one that did not leave on its own is gone now
            c.session.deinit();
            gpa.destroy(c);
        }

        /// Sends what the session has queued now, without reading (after a command that queued something).
        pub fn push(c: *@This()) void {
            c.flush();
        }

        /// What the program wrote on its standard error, the first bytes (see `Transport.stderrText`); empty on Windows.
        pub fn standardError(c: *const @This()) []const u8 {
            return c.transport.stderrText();
        }

        /// The descriptors to sleep on until the process says something (see `Transport.watchFds`).
        pub fn watchFds(c: *const @This(), out: *[2]i32) []const i32 {
            if (c.gone) return out[0..0];
            return c.transport.watchFds(out);
        }

        /// One round: what the process sent is handled, and what is queued to send goes out. Never blocks.
        pub fn update(c: *@This()) void {
            c.transport.pump();
            while (true) {
                const body = c.transport.next() catch {
                    c.gone = true;
                    Hooks.broke(&c.session); // a header that is not one: nothing more can be read
                    return;
                } orelse break;
                c.session.receive(body) catch {}; // out of memory loses a message, not the session
            }
            c.flush();
            if (c.transport.eof) {
                c.gone = true;
                Hooks.broke(&c.session);
            }
        }

        fn flush(c: *@This()) void {
            while (c.session.takeOutgoing()) |body| {
                defer c.gpa.free(body);
                c.transport.send(body) catch return;
            }
            c.transport.pump();
        }
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn sleepMs(io: std.Io, ms: u64) void {
    const d: std.Io.Clock.Duration = .{ .raw = .{ .nanoseconds = @intCast(ms * std.time.ns_per_ms) }, .clock = .awake };
    d.sleep(io) catch {};
}

/// A session that says one thing and hears it back: the message it queues is framed, and the transport frames it again, so the
/// body that comes back is the framed message itself.
const FakeSession = struct {
    gpa: std.mem.Allocator,
    /// The message to send, framed; null once it is handed over.
    out: ?[]u8 = null,
    /// How many bodies came in.
    heard: usize = 0,
    /// The last body that came in, owned.
    last: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator) FakeSession {
        return .{ .gpa = gpa, .out = frame.frame(gpa, "hello") catch @panic("out of memory") };
    }

    pub fn deinit(s: *FakeSession) void {
        if (s.out) |o| s.gpa.free(o);
        s.out = null;
        if (s.last) |l| s.gpa.free(l);
        s.last = null;
    }

    pub fn takeOutgoing(s: *FakeSession) ?[]u8 {
        const o = s.out orelse return null;
        s.out = null;
        return o;
    }

    pub fn receive(s: *FakeSession, body: []const u8) !void {
        s.heard += 1;
        if (s.last) |l| s.gpa.free(l);
        s.last = try s.gpa.dupe(u8, body);
    }
};

/// What the hooks were asked to do.
var opened_count: usize = 0;
var closed_count: usize = 0;
var broke_count: usize = 0;

const FakeHooks = struct {
    pub fn open(session: *FakeSession, gpa: std.mem.Allocator, root: []const u8) !void {
        _ = session;
        _ = gpa;
        _ = root;
        opened_count += 1;
    }

    pub fn close(session: *FakeSession) void {
        _ = session;
        closed_count += 1;
    }

    pub fn broke(session: *FakeSession) void {
        _ = session;
        broke_count += 1;
    }
};

test "the client sends what the session queued, hears it back, and tells the hooks" {
    const Fake = Client(FakeSession, FakeHooks);
    opened_count = 0;
    closed_count = 0;
    broke_count = 0;

    var c = Fake.start(testing.allocator, testing.io, &.{"cat"}, ".", null) catch return error.SkipZigTest;
    var ended = false;
    defer if (!ended) c.deinit();
    try testing.expectEqual(@as(usize, 1), opened_count); // the conversation opened
    try testing.expectEqual(@as(usize, 0), closed_count);
    try testing.expectEqual(@as(usize, 0), broke_count);

    // `cat` sends back what it is given: the message the session queued comes back
    var tries: usize = 0;
    while (c.session.heard == 0 and tries < 400) : (tries += 1) {
        c.update();
        if (c.session.heard == 0) sleepMs(testing.io, 5);
    }
    try testing.expectEqual(@as(usize, 1), c.session.heard);
    try testing.expectEqualStrings("Content-Length: 5\r\n\r\nhello", c.session.last.?);
    try testing.expectEqual(@as(usize, 0), broke_count);
    try testing.expect(!c.gone);

    // a message that is not a frame breaks the stream: the hook is told, and the client is gone
    const in_f = c.transport.child.stdin.?;
    try in_f.writeStreamingAll(testing.io, "not a frame\r\n\r\n");
    tries = 0;
    while (broke_count == 0 and tries < 400) : (tries += 1) {
        c.update();
        if (broke_count == 0) sleepMs(testing.io, 5);
    }
    try testing.expectEqual(@as(usize, 1), broke_count);
    try testing.expect(c.gone);

    // ending the client asks the process to leave
    c.deinit();
    ended = true;
    try testing.expectEqual(@as(usize, 1), closed_count);
}
