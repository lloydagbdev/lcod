//! `fugon --listen` in the terminal editor: the listener (`src/listen`) and the doorbell that wakes vaxis's loop. The loop is vaxis's, so the transport's threads cannot wait
//! on it: they ring, and `main` turns the ring into one `.remote` event (at most one is waiting) and calls `serve` on its own thread, the editor's.
const std = @import("std");
const editor = @import("editor");
const listen = @import("listen");
const keymap = @import("keymap");

pub const Listening = struct {
    hub: listen.Hub,
    transport: *listen.Transport,
    /// A `.remote` event is in the loop's queue and `serve` has not run since: ringing again adds nothing.
    pending: std.atomic.Value(bool) = .init(false),
    /// What posts the event: given by `main`, which knows its own `Event`. Called from the transport's threads; it must not block, and says whether the event was queued.
    /// A digest of who was attached when `attachedChanged` last looked.
    shown: u64 = 0,
    post_ctx: *anyopaque,
    post: *const fn (ctx: *anyopaque) bool,

    pub const Error = listen.transport.StartError;

    /// Starts listening under `runtime_dir`. `self` must stay where it is: the transport's threads hold its address.
    pub fn start(self: *Listening, gpa: std.mem.Allocator, io: std.Io, runtime_dir: []const u8, root: []const u8, post_ctx: *anyopaque, post: *const fn (ctx: *anyopaque) bool) Error!void {
        self.* = .{ .hub = listen.Hub.init(gpa), .transport = undefined, .post_ctx = post_ctx, .post = post };
        errdefer self.hub.deinit();
        self.transport = try listen.Transport.start(gpa, io, runtime_dir, root, .{ .ctx = self, .call = ring });
    }

    fn ring(ctx: ?*anyopaque) void {
        const self: *Listening = @ptrCast(@alignCast(ctx.?));
        if (self.pending.swap(true, .acq_rel)) return;
        // a queue that is full takes nothing: the next tick serves anyway, so the flag is cleared and the doorbell may ring again
        if (!self.post(self.post_ctx)) self.pending.store(false, .release);
    }

    /// The editor's thread: takes what peers sent, answers it, lets go of connections that ended.
    pub fn serve(self: *Listening, rt: *editor.Runtime) void {
        self.pending.store(false, .release);
        self.transport.serve(&self.hub, rt);
    }

    /// Once per time the runtime's events are reported (`Ui.reportEvents` clears them): the hub copies them, and says what changed in the buffers.
    pub fn observe(self: *Listening, rt: *const editor.Runtime) std.mem.Allocator.Error!void {
        try self.hub.observe(rt);
    }

    /// What the status bar says: that it listens, and who is attached (their names, joined with ", ", written into `names`; a name that does not fit is left out).
    pub fn status(self: *const Listening, names: []u8) keymap.status.Listener {
        var w: usize = 0;
        for (self.hub.sessions.items) |s| {
            const sep: usize = if (w > 0) 2 else 0;
            if (w + sep + s.name.len > names.len) break;
            if (sep > 0) {
                @memcpy(names[w..][0..2], ", ");
                w += 2;
            }
            @memcpy(names[w..][0..s.name.len], s.name);
            w += s.name.len;
        }
        return .{ .listening = true, .peers = self.hub.sessions.items.len, .names = names[0..w] };
    }

    /// Whether who is attached (the status bar's words) is not what it was when this last looked: the bar is drawn again, since nothing else would make it. A name is hashed,
    /// so a peer that leaves and another that comes with the same count is still a change.
    pub fn attachedChanged(self: *Listening) bool {
        var h = std.hash.Wyhash.init(0);
        for (self.hub.sessions.items) |s| {
            h.update(s.name);
            h.update(&.{0});
        }
        const now = h.final();
        const changed = now != self.shown;
        self.shown = now;
        return changed;
    }

    /// Closes every peer's connection (they may connect again); how many.
    pub fn dropAll(self: *Listening) usize {
        return self.transport.dropAll(&self.hub);
    }

    /// Stops listening: connections end, the socket and the info file are removed.
    pub fn deinit(self: *Listening) void {
        self.transport.stop(&self.hub);
        self.hub.deinit();
    }

    /// Where it listens.
    pub fn socketPath(self: *const Listening) []const u8 {
        return self.transport.socketPath();
    }
};
