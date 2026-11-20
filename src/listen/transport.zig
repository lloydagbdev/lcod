//! The socket under `conn.zig`: it listens on a unix socket in a directory only the user can enter, accepts connections of the user's own processes, and moves bytes between
//! each connection and its `Connection`. The editor's thread calls `serve` once per turn of its loop; nothing else touches the editor.
//!
//! The threads (the editor owns no thread, this host code does): one accepts; each connection has a reader and a writer. They only move bytes, in lists guarded by a mutex,
//! and ring a doorbell (`Wake`) that the host turns into an event of its loop. A peer that does not read blocks its own writer, and a peer that does not write blocks its
//! own reader; the editor's thread never waits on a socket or on either of them. A host's doorbell must not block (post one event, and only if none is waiting).
//!
//! Where it lives: `<runtime dir>/fugon/`, which must belong to the user and have no permission for anyone else (it is created `0700`; one that is not is refused). The socket
//! is `<pid>.sock` (`0600`) and `<pid>.info` says what it serves (`pid=`, `root=`, `socket=`, one per line), so a program finds the editor of a project by reading the
//! directory and checking the pid. There is no fallback to a shared directory such as `/tmp`. On Linux a connection whose process belongs to another user is closed before
//! anything is read from it (`SO_PEERCRED`). Only Linux is supported so far; elsewhere `start` fails with `error.Unsupported`.
const std = @import("std");
const builtin = @import("builtin");
const editor = @import("editor");
const hub_mod = @import("hub.zig");
const conn_mod = @import("conn.zig");

const linux = std.os.linux;

/// Whether this platform can listen (see the top of the file).
pub const supported = builtin.os.tag == .linux;

/// The most connections at once, attached or not: each costs two threads and a reader's storage. A connection past it is closed on arrival.
pub const max_connections: usize = hub_mod.max_sessions;

/// How much a reader thread takes from a socket at once.
const read_chunk: usize = 16 * 1024;

/// The most bytes a connection may have received and the editor not yet taken: a peer that sends faster than the editor's turns is made to wait (its reader sleeps),
/// not given memory.
const max_inbox_bytes: usize = 4 * conn_mod.max_request_frame;

/// The most bytes the editor's thread holds for a connection between taking them from its socket thread and answering them. With the inbox, this is what a peer that sends faster
/// than the editor answers can make the editor keep: past it the socket thread stops taking bytes (a peer that sends faster than the editor takes waits there).
const max_carry_bytes: usize = max_inbox_bytes;

/// What one turn of the editor's loop does for the peers, over all of them: at most this many requests, and no more once their answers made this many bytes (a `read`
/// answers up to a megabyte). A turn is what a keystroke waits behind, so the most it costs is bounded, whatever the peers do; the rest waits for the next turn, which the
/// transport asks for. Connections are served in turn, one request each, so a peer that floods does not starve the others.
pub const max_requests_per_turn: usize = 8;
pub const max_answer_bytes_per_turn: usize = 2 * 1024 * 1024;

/// What a connection that arrives while the transport is paused is told. An adapter shows it to its agent, so it says what to do, not only what happened.
pub const paused_reason = "paused: the user has disconnected agents from this editor; do not try again unless they ask";

/// How long a reader waits for room in a full inbox before looking again.
const inbox_wait_ms: i64 = 2;

/// How long `stop` waits for the connection threads to end (they are told to, and their sockets shut down).
const stop_wait_ms: i64 = 2000;

/// What the transport rings when something is waiting for `serve`: from any thread, and it must not block.
pub const Wake = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque) void,

    fn ring(w: Wake) void {
        w.call(w.ctx);
    }
};

pub const StartError = error{
    Unsupported,
    /// The directory exists and is not the user's alone (another owner, or permission for group or others), or is not a directory.
    UnsafeDirectory,
    NameTooLong,
    OutOfMemory,
    /// Anything the file system or the socket said: the editor goes on without listening.
    Failed,
};

/// One connection's share between its threads and the editor's thread.
const Slot = struct {
    stream: std.Io.net.Stream,
    mutex: std.Io.Mutex = .init,
    /// Received, not yet taken by `serve`. Guarded by `mutex`.
    inbox: std.ArrayList(u8) = .empty,
    /// Replies, not yet written. Guarded by `mutex`.
    outbox: std.ArrayList(u8) = .empty,
    /// `serve` is done with the connection: the writer sends what is queued and ends. Guarded by `mutex`.
    closing: bool = false,
    /// The reader saw the peer close, or a read fail.
    eof: std.atomic.Value(bool) = .init(false),
    /// Both threads have ended and the stream is closed.
    finished: std.atomic.Value(bool) = .init(false),
    /// Threads still running; the last one closes the stream.
    running: std.atomic.Value(u32) = .init(2),
    /// The stream's descriptor is still open: shutting it down after the last thread closed it is a bug, so both happen under `mutex`. Guarded by `mutex`.
    stream_open: bool = true,
    /// The writer waits on it.
    out_ready: std.Io.Event = .unset,
    /// The editor's thread only.
    conn: ?*conn_mod.Connection = null,
    retired: bool = false,
    /// Arrived while the transport was paused: its connection answers `denied` and ends.
    refusing: bool = false,
    /// Bytes taken from the inbox and not yet offered to the connection.
    carry: std.ArrayList(u8) = .empty,
    /// The peer had left when the inbox was last taken: everything it sent is in `carry` or the connection.
    eof_seen: bool = false,
    /// The last request the connection was asked for in this turn was answered, so another may be waiting.
    last_served: bool = false,
};

pub const Transport = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []u8,
    sock_path: []u8,
    info_path: []u8,
    server: std.Io.net.Server,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    /// Accepted and not yet taken by `serve`. Guarded by `mutex`.
    fresh: std.ArrayList(*Slot) = .empty,
    /// The editor's thread only.
    slots: std.ArrayList(*Slot) = .empty,
    /// The user has disconnected the agents and refuses new ones: a connection that arrives is told so (`paused_reason`) and closed, and is never a session.
    paused: std.atomic.Value(bool) = .init(false),
    /// Slots not yet freed: what the accept thread counts against `max_connections`.
    live: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    /// A list `serve` swaps a connection's inbox into, so the bytes are read outside the mutex.
    scratch: std.ArrayList(u8) = .empty,
    /// Where the next turn starts looking for a connection to serve, so no connection is always last.
    cursor: usize = 0,
    /// What the last turn did, and how many requests were answered in all: for tests and a status line.
    last_turn_requests: usize = 0,
    last_turn_bytes: usize = 0,
    served_total: u64 = 0,

    /// Starts listening under `runtime_dir` (an absolute path: `$XDG_RUNTIME_DIR`) and writes what a client needs to find it. `root` is the project the editor works in.
    pub fn start(gpa: std.mem.Allocator, io: std.Io, runtime_dir: []const u8, root: []const u8, wake: Wake) StartError!*Transport {
        if (!supported) return error.Unsupported;
        const dir_path = try std.fmt.allocPrint(gpa, "{s}/fugon", .{std.mem.trimEnd(u8, runtime_dir, "/")});
        errdefer gpa.free(dir_path);
        try ensurePrivateDir(io, dir_path);
        const pid: u32 = @intCast(linux.getpid());
        const sock_path = try std.fmt.allocPrint(gpa, "{s}/{d}.sock", .{ dir_path, pid });
        errdefer gpa.free(sock_path);
        const info_path = try std.fmt.allocPrint(gpa, "{s}/{d}.info", .{ dir_path, pid });
        errdefer gpa.free(info_path);

        // a socket left by a process that had this pid before, or by a crash of ours
        std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};
        const address = std.Io.net.UnixAddress.init(sock_path) catch return error.NameTooLong;
        var server = address.listen(io, .{}) catch return error.Failed;
        errdefer server.deinit(io);
        std.Io.Dir.cwd().setFilePermissions(io, sock_path, .fromMode(0o600), .{}) catch return error.Failed;
        errdefer std.Io.Dir.deleteFileAbsolute(io, sock_path) catch {};

        const info = try std.fmt.allocPrint(gpa, "pid={d}\nroot={s}\nsocket={s}\n", .{ pid, root, sock_path });
        defer gpa.free(info);
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = info_path, .data = info }) catch return error.Failed;
        errdefer std.Io.Dir.deleteFileAbsolute(io, info_path) catch {};
        std.Io.Dir.cwd().setFilePermissions(io, info_path, .fromMode(0o600), .{}) catch return error.Failed;

        const t = try gpa.create(Transport);
        errdefer gpa.destroy(t);
        t.* = .{ .gpa = gpa, .io = io, .dir_path = dir_path, .sock_path = sock_path, .info_path = info_path, .server = server, .wake = wake };
        t.accept_thread = std.Thread.spawn(.{}, acceptLoop, .{t}) catch return error.Failed;
        return t;
    }

    /// Refuses (or accepts again) new connections. The ones attached are not touched: `dropAll` closes them.
    pub fn setPaused(t: *Transport, on: bool) void {
        t.paused.store(on, .release);
    }

    pub fn isPaused(t: *const Transport) bool {
        return t.paused.load(.acquire);
    }

    /// Where it listens.
    pub fn socketPath(t: *const Transport) []const u8 {
        return t.sock_path;
    }

    /// The editor's thread, once per turn of its loop (and whenever the doorbell rang): takes what peers sent, answers it, queues the replies, and lets go of connections that
    /// ended. Never waits on a socket.
    pub fn serve(t: *Transport, hub: *hub_mod.Hub, rt: *editor.Runtime) void {
        t.mutex.lockUncancelable(t.io);
        t.slots.appendSlice(t.gpa, t.fresh.items) catch {
            // no room to keep them: they are closed, not left half known
            for (t.fresh.items) |s| t.shut(s);
        };
        t.fresh.clearRetainingCapacity();
        t.mutex.unlock(t.io);

        // what arrived, and the connections that are over and gone
        var i: usize = 0;
        while (i < t.slots.items.len) {
            const slot = t.slots.items[i];
            if (slot.finished.load(.acquire)) {
                t.free(slot, hub);
                _ = t.slots.orderedRemove(i);
                continue;
            }
            t.intake(slot);
            i += 1;
        }

        // the work, within the turn's budget, one request per connection in turn
        var requests_left: usize = max_requests_per_turn;
        var bytes_left: usize = max_answer_bytes_per_turn;
        t.last_turn_requests = 0;
        t.last_turn_bytes = 0;
        const n = t.slots.items.len;
        var visited: usize = 0;
        var idle: usize = 0; // visits in a row that found nothing to do: every connection has been asked
        while (n > 0 and requests_left > 0 and bytes_left > 0 and idle < n) {
            const slot = t.slots.items[(t.cursor + visited) % n];
            visited += 1;
            switch (t.stepSlot(slot, hub, rt)) {
                .served => |bytes| {
                    requests_left -= 1;
                    bytes_left -|= bytes;
                    t.last_turn_requests += 1;
                    t.last_turn_bytes += bytes;
                    t.served_total += 1;
                    idle = 0;
                },
                else => idle += 1,
            }
        }
        if (n > 0) t.cursor = (t.cursor + visited) % n;

        // the replies, and the connections that are over
        for (t.slots.items) |slot| t.flush(slot, hub);
        // a turn that ran out of budget leaves work: ask for the next one now, not at the next tick
        if (requests_left == 0 or bytes_left == 0) t.wake.ring();
    }

    /// Closes the connection of every peer that is attached (or on its way to be): their sessions end, and the sockets are shut. The transport keeps listening, so a program may
    /// connect again. How many connections were closed.
    pub fn dropAll(t: *Transport, hub: *hub_mod.Hub) usize {
        t.mutex.lockUncancelable(t.io);
        t.slots.appendSlice(t.gpa, t.fresh.items) catch {
            for (t.fresh.items) |s| t.shut(s);
        };
        t.fresh.clearRetainingCapacity();
        t.mutex.unlock(t.io);
        var n: usize = 0;
        for (t.slots.items) |slot| {
            if (slot.retired or slot.finished.load(.acquire)) continue;
            t.retire(slot, hub);
            t.shut(slot);
            n += 1;
        }
        return n;
    }

    /// Takes what the connection's reader thread has put in its inbox, as long as the editor's thread holds no more than it may.
    fn intake(t: *Transport, slot: *Slot) void {
        if (slot.retired or slot.carry.items.len >= max_carry_bytes) return;
        // `eof` first: the reader puts what it read in the inbox before it says the peer left, so what is taken after seeing it is everything there will be
        const eof = slot.eof.load(.acquire);
        slot.mutex.lockUncancelable(t.io);
        std.mem.swap(std.ArrayList(u8), &slot.inbox, &t.scratch);
        slot.mutex.unlock(t.io);
        defer t.scratch.clearRetainingCapacity();
        slot.carry.appendSlice(t.gpa, t.scratch.items) catch {
            slot.eof_seen = true; // no memory to hold it: the connection ends, rather than lose bytes in the middle of a frame
            slot.carry.clearRetainingCapacity();
            return;
        };
        slot.eof_seen = eof;
    }

    /// One request of the connection, if it has a whole one.
    fn stepSlot(t: *Transport, slot: *Slot, hub: *hub_mod.Hub, rt: *editor.Runtime) conn_mod.Connection.Step {
        slot.last_served = false;
        if (slot.retired) return .none;
        if (slot.conn == null) {
            if (slot.carry.items.len == 0) return .none;
            slot.conn = conn_mod.Connection.create(t.gpa) catch null;
            if (slot.conn == null) {
                t.retire(slot, hub);
                return .none;
            }
            if (slot.refusing) slot.conn.?.refusing = paused_reason;
        }
        const c = slot.conn.?;
        if (slot.carry.items.len > 0) {
            const taken = c.accept(slot.carry.items);
            slot.carry.replaceRangeAssumeCapacity(0, taken, &.{});
        }
        const result = c.step(hub, rt);
        slot.last_served = result == .served;
        return result;
    }

    /// Queues what the connection answered for its writer, and ends the connection when it is over: it broke the rules, or the peer left and everything it sent is answered.
    fn flush(t: *Transport, slot: *Slot, hub: *hub_mod.Hub) void {
        if (slot.retired) return;
        if (slot.conn) |c| {
            const out = c.output();
            if (out.len > 0) {
                slot.mutex.lockUncancelable(t.io);
                const room = slot.outbox.items.len + out.len <= conn_mod.max_output_bytes;
                if (room) slot.outbox.appendSlice(t.gpa, out) catch {
                    slot.closing = true;
                };
                slot.mutex.unlock(t.io);
                if (!room) c.closed = true;
                c.written(out.len);
                slot.out_ready.set(t.io);
            }
            if (c.closed) return t.retire(slot, hub);
        }
        const more = slot.carry.items.len > 0 or slot.last_served;
        if (slot.eof_seen and !more) t.retire(slot, hub);
    }

    /// The connection is over (the peer left, or it broke the rules): its session ends, what was queued is written, and the sockets are shut.
    fn retire(t: *Transport, slot: *Slot, hub: *hub_mod.Hub) void {
        slot.retired = true;
        if (slot.conn) |c| hub.leave(&c.peer);
        slot.mutex.lockUncancelable(t.io);
        slot.closing = true;
        slot.mutex.unlock(t.io);
        slot.out_ready.set(t.io);
    }

    /// Shuts the connection's socket (a blocked read or write returns), if it is still open.
    fn shutStream(t: *Transport, slot: *Slot) void {
        slot.mutex.lockUncancelable(t.io);
        defer slot.mutex.unlock(t.io);
        if (slot.stream_open) slot.stream.shutdown(t.io, .both) catch {};
    }

    /// Tells a connection's threads to end now: nothing more is written, and the socket is shut so a blocked read returns.
    fn shut(t: *Transport, slot: *Slot) void {
        slot.mutex.lockUncancelable(t.io);
        slot.closing = true;
        slot.mutex.unlock(t.io);
        t.shutStream(slot);
        slot.out_ready.set(t.io);
    }

    fn free(t: *Transport, slot: *Slot, hub: *hub_mod.Hub) void {
        if (slot.conn) |c| c.destroy(hub);
        slot.inbox.deinit(t.gpa);
        slot.outbox.deinit(t.gpa);
        slot.carry.deinit(t.gpa);
        t.gpa.destroy(slot);
        _ = t.live.fetchSub(1, .acq_rel);
    }

    /// Ends listening: the connections are told to end and their sockets shut, the files are removed. Waits a bounded time for the threads. After it the transport is gone.
    pub fn stop(t: *Transport, hub: *hub_mod.Hub) void {
        t.stopping.store(true, .release);
        // the accept thread is blocked in `accept`: a connection of our own makes it look at `stopping`
        if (std.Io.net.UnixAddress.init(t.sock_path)) |address| {
            if (address.connect(t.io)) |stream| stream.close(t.io) else |_| {}
        } else |_| {}
        if (t.accept_thread) |th| th.join();

        t.mutex.lockUncancelable(t.io);
        t.slots.appendSlice(t.gpa, t.fresh.items) catch {};
        t.fresh.clearRetainingCapacity();
        t.mutex.unlock(t.io);
        for (t.slots.items) |slot| t.shut(slot);
        var waited: i64 = 0;
        while (waited < stop_wait_ms) : (waited += 2) {
            var all = true;
            for (t.slots.items) |slot| {
                if (!slot.finished.load(.acquire)) all = false;
            }
            if (all) break;
            t.io.sleep(.fromMilliseconds(2), .awake) catch {};
        }
        // a thread that did not end keeps its slot: freeing it under a running thread is worse than the leak
        for (t.slots.items) |slot| {
            if (slot.finished.load(.acquire)) t.free(slot, hub);
        }
        t.slots.deinit(t.gpa);
        t.fresh.deinit(t.gpa);
        t.scratch.deinit(t.gpa);
        t.server.deinit(t.io);
        std.Io.Dir.deleteFileAbsolute(t.io, t.sock_path) catch {};
        std.Io.Dir.deleteFileAbsolute(t.io, t.info_path) catch {};
        t.gpa.free(t.dir_path);
        t.gpa.free(t.sock_path);
        t.gpa.free(t.info_path);
        t.gpa.destroy(t);
    }
};

// ---- the threads ----

fn acceptLoop(t: *Transport) void {
    while (!t.stopping.load(.acquire)) {
        const stream = t.server.accept(t.io) catch |e| switch (e) {
            error.SocketNotListening => return,
            else => {
                // out of descriptors or memory: do not spin on it
                t.io.sleep(.fromMilliseconds(50), .awake) catch {};
                continue;
            },
        };
        if (t.stopping.load(.acquire) or !peerIsUs(stream) or t.live.load(.acquire) >= max_connections) {
            stream.close(t.io);
            continue;
        }
        const slot = t.gpa.create(Slot) catch {
            stream.close(t.io);
            continue;
        };
        slot.* = .{ .stream = stream, .refusing = t.paused.load(.acquire) };
        _ = t.live.fetchAdd(1, .acq_rel);
        const reader = std.Thread.spawn(.{}, readLoop, .{ t, slot }) catch {
            stream.close(t.io);
            t.gpa.destroy(slot);
            _ = t.live.fetchSub(1, .acq_rel);
            continue;
        };
        reader.detach();
        const writer = std.Thread.spawn(.{}, writeLoop, .{ t, slot }) catch {
            // the reader runs and the slot is shared: end it through the writer's share of the count
            slot.eof.store(true, .release);
            t.shutStream(slot);
            _ = slot.running.fetchSub(1, .acq_rel);
            continue;
        };
        writer.detach();
        t.mutex.lockUncancelable(t.io);
        t.fresh.append(t.gpa, slot) catch {
            // not kept in the list `serve` reads: its threads end, and the slot with them is left to `stop` (it is freed there if found, else it is a small leak)
            slot.eof.store(true, .release);
            t.shutStream(slot);
        };
        t.mutex.unlock(t.io);
        t.wake.ring();
    }
}

/// The rule for who may connect: the process on the other end belongs to the user the editor runs as, and to nobody else (root included: a connection of another user's is
/// closed before anything is read from it). A function of two numbers, so the refusal is tested without a second user.
pub fn peerAllowed(peer_uid: u32, own_uid: u32) bool {
    return peer_uid == own_uid;
}

/// Whether the process on the other end of a connection is the user's own. Where the platform cannot say, the directory's permissions are all there is.
fn peerIsUs(stream: std.Io.net.Stream) bool {
    if (builtin.os.tag != .linux) return true;
    const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };
    var cred: Ucred = undefined;
    var len: u32 = @sizeOf(Ucred);
    const rc = linux.getsockopt(stream.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, @ptrCast(&cred), &len);
    if (linux.errno(rc) != .SUCCESS) return false;
    return peerAllowed(cred.uid, linux.geteuid());
}

fn readLoop(t: *Transport, slot: *Slot) void {
    var buf: [read_chunk]u8 = undefined;
    read: while (true) {
        var data = [_][]u8{&buf};
        const n = slot.stream.read(t.io, &data) catch break;
        if (n == 0) break;
        // a peer that sends faster than the editor takes waits here
        while (true) {
            slot.mutex.lockUncancelable(t.io);
            if (slot.inbox.items.len < max_inbox_bytes and !slot.closing) {
                const ok = if (slot.inbox.appendSlice(t.gpa, buf[0..n])) true else |_| false;
                slot.mutex.unlock(t.io);
                if (!ok) break :read;
                break;
            }
            const stop = slot.closing;
            slot.mutex.unlock(t.io);
            if (stop) break :read;
            t.io.sleep(.fromMilliseconds(inbox_wait_ms), .awake) catch {};
        }
        t.wake.ring();
    }
    slot.eof.store(true, .release);
    slot.out_ready.set(t.io); // the writer may be waiting for work that will not come
    t.wake.ring();
    threadDone(t, slot);
}

fn writeLoop(t: *Transport, slot: *Slot) void {
    var local: std.ArrayList(u8) = .empty;
    defer local.deinit(t.gpa);
    var wbuf: [4096]u8 = undefined;
    while (true) {
        slot.out_ready.waitUncancelable(t.io);
        slot.out_ready.reset();
        slot.mutex.lockUncancelable(t.io);
        std.mem.swap(std.ArrayList(u8), &slot.outbox, &local);
        const closing = slot.closing;
        slot.mutex.unlock(t.io);
        if (local.items.len > 0) {
            var w = slot.stream.writer(t.io, &wbuf);
            w.interface.writeAll(local.items) catch break;
            w.interface.flush() catch break;
            local.clearRetainingCapacity();
        }
        if (closing or slot.eof.load(.acquire)) break;
    }
    threadDone(t, slot);
}

/// One of a connection's two threads is ending: the other is told to (its socket is shut), and the last one closes the stream.
fn threadDone(t: *Transport, slot: *Slot) void {
    t.shutStream(slot);
    slot.mutex.lockUncancelable(t.io);
    slot.closing = true;
    slot.mutex.unlock(t.io);
    slot.out_ready.set(t.io);
    if (slot.running.fetchSub(1, .acq_rel) == 1) {
        slot.mutex.lockUncancelable(t.io);
        slot.stream_open = false;
        slot.mutex.unlock(t.io);
        slot.stream.close(t.io);
        slot.finished.store(true, .release);
        t.wake.ring(); // `serve` frees it
    }
}

// ---- the directory ----

/// Creates `path` as a directory only the user can enter, or checks that the one there is: a directory that is not ours, or that others may enter, is not used.
fn ensurePrivateDir(io: std.Io, path: []const u8) StartError!void {
    std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return error.Failed,
    };
    var zbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= zbuf.len) return error.NameTooLong;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, @ptrCast(&zbuf), 0, .{ .TYPE = true, .MODE = true, .UID = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return error.Failed;
    const kind = st.mode & linux.S.IFMT;
    if (kind != linux.S.IFDIR) return error.UnsafeDirectory;
    if (st.uid != linux.geteuid()) return error.UnsafeDirectory;
    if (st.mode & 0o077 != 0) return error.UnsafeDirectory;
}

test "only the user's own uid may connect: another user's, and root's, are refused" {
    try std.testing.expect(peerAllowed(1000, 1000));
    try std.testing.expect(!peerAllowed(1001, 1000));
    try std.testing.expect(!peerAllowed(0, 1000)); // root is another user too
    try std.testing.expect(peerAllowed(0, 0)); // an editor run as root serves root
    try std.testing.expect(!peerAllowed(std.math.maxInt(u32), 1000));
}
