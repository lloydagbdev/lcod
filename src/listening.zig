//! `lcod --listen` in the terminal editor: the listener (`src/listen`) and the doorbell that wakes vaxis's loop. The loop is vaxis's, so the transport's threads cannot wait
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

    /// Starts listening under `runtime_dir`. `global_ignore` is git's global ignore file when the environment says where it is (`globalIgnorePath`): what git ignores is not
    /// shared. `self` must stay where it is: the transport's threads hold its address.
    pub fn start(self: *Listening, gpa: std.mem.Allocator, io: std.Io, runtime_dir: []const u8, root: []const u8, global_ignore: ?[]const u8, post_ctx: *anyopaque, post: *const fn (ctx: *anyopaque) bool) Error!void {
        self.* = .{ .hub = listen.Hub.init(gpa), .transport = undefined, .post_ctx = post_ctx, .post = post };
        errdefer self.hub.deinit();
        self.hub.git_ignore = true;
        if (global_ignore) |p| self.hub.setGlobalIgnore(p) catch {}; // without it only the repository's own files count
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
    pub fn observe(self: *Listening, rt: *editor.Runtime) std.mem.Allocator.Error!void {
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
        return .{ .listening = true, .paused = self.transport.isPaused(), .peers = self.hub.sessions.items.len, .names = names[0..w], .proposals = listen.proposals.pendingCount(&self.hub) };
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

    /// The user's answer to the oldest pending proposal (`Alt+K i v`, `y`, `x`): what to say, written into `out`. Accepting applies it as one undo step marked as the
    /// proposer's; a proposal the text moved under is refused and says so.
    pub fn review(self: *Listening, rt: *editor.Runtime, what: keymap.Review, id_wanted: u32, out: []u8) []const u8 {
        const p = self.pendingProposal(rt, id_wanted) orelse return if (id_wanted == 0) "no proposal is waiting" else "that proposal is not pending any more";
        const id = p.id;
        switch (what) {
            .show => {
                var first: [60]u8 = undefined;
                var second: [60]u8 = undefined;
                const old = oneLine(&first, if (p.edits.len > 0) p.edits[0].old else "");
                const new = oneLine(&second, if (p.edits.len > 0) p.edits[0].new else "");
                return std.fmt.bufPrint(out, "#{d} {s}: \"{s}\" ({d} edit{s}) {s} => {s}  [Alt+K i y accepts, i x rejects]", .{ id, p.name, p.summary, p.edits.len, if (p.edits.len == 1) "" else "s", old, new }) catch "a proposal is waiting";
            },
            .accept => {
                listen.proposals.accept(&self.hub, rt, id) catch |err| return switch (err) {
                    error.Conflicted => "the text changed under that proposal: it is dropped",
                    error.NotPending => "that proposal is not pending any more",
                    error.OutOfMemory => "out of memory",
                };
                return "accepted: it is one undo step, marked as the agent's";
            },
            .reject => {
                listen.proposals.reject(&self.hub, rt, id) catch return "that proposal is not pending any more";
                return "rejected; the agent is told";
            },
        }
    }

    /// The pending proposal `id` (the oldest one when 0), after the ones the text moved under are dropped.
    fn pendingProposal(self: *Listening, rt: *editor.Runtime, id: u32) ?*const listen.proposals.Proposal {
        listen.proposals.sync(&self.hub, rt) catch return null;
        for (self.hub.proposals.items.items) |*p| {
            if (p.state == .pending and (id == 0 or p.id == id)) return p;
        }
        return null;
    }

    /// The oldest pending proposal as the review shows it: a `@` header (who, why), then each edit with its removed (`-`) and added (`+`) lines. Long proposals are cut.
    pub fn diff(self: *Listening, rt: *editor.Runtime, gpa: std.mem.Allocator) ?keymap.Diff {
        const p = self.pendingProposal(rt, 0) orelse return null;
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        diffText(&text, gpa, p.*) catch return null;
        return .{ .id = p.id, .text = text.toOwnedSlice(gpa) catch return null };
    }

    /// Closes every peer's connection and refuses new ones until `allow`: the user has cut the agents off, and a program that connects again at once would make that nothing.
    /// How many connections there were.
    pub fn dropAll(self: *Listening) usize {
        self.transport.setPaused(true);
        return self.transport.dropAll(&self.hub);
    }

    /// Accepts connections again.
    pub fn allow(self: *Listening) void {
        self.transport.setPaused(false);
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

/// `text` on one line, cut to fit `buf` (line breaks written as `\n` marks are not needed: they become spaces).
fn oneLine(buf: []u8, text: []const u8) []const u8 {
    const n = @min(buf.len, text.len);
    for (text[0..n], 0..) |c, i| buf[i] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
    return buf[0..n];
}

/// The tool program `name` that sits next to this executable, else `name` itself (found on `PATH` when it is run).
pub fn siblingTool(arena: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.process.executablePath(io, &buf) catch return name;
    const dir = std.fs.path.dirname(buf[0..n]) orelse return name;
    const path = try std.fs.path.join(arena, &.{ dir, name });
    std.Io.Dir.cwd().access(io, path, .{}) catch return name;
    return path;
}

/// The most the review's text holds: a proposal bigger than this shows its first part and says so.
const max_diff_bytes: usize = 48 * 1024;

fn diffText(text: *std.ArrayList(u8), gpa: std.mem.Allocator, p: listen.proposals.Proposal) std.mem.Allocator.Error!void {
    try text.print(gpa, "@ #{d} {s}: {s}\n", .{ p.id, p.name, p.summary });
    for (p.edits, 0..) |e, i| {
        try text.print(gpa, "@@ edit {d} of {d}\n", .{ i + 1, p.edits.len });
        try diffSide(text, gpa, '-', e.old);
        try diffSide(text, gpa, '+', e.new);
        if (text.items.len > max_diff_bytes) {
            try text.appendSlice(gpa, "@ the rest is not shown\n");
            return;
        }
    }
}

/// `side` in front of each line of `part` (tabs as four spaces, carriage returns dropped); a part that is empty has no line.
fn diffSide(text: *std.ArrayList(u8), gpa: std.mem.Allocator, side: u8, part: []const u8) std.mem.Allocator.Error!void {
    if (part.len == 0) return;
    const body = if (part[part.len - 1] == '\n') part[0 .. part.len - 1] else part;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |line| {
        if (text.items.len > max_diff_bytes) return;
        try text.append(gpa, side);
        for (line) |c| switch (c) {
            '\r' => {},
            '\t' => try text.appendSlice(gpa, "    "),
            else => try text.append(gpa, c),
        };
        try text.append(gpa, '\n');
    }
}

/// What the keymap's listener actions and the status bar ask of a host's listener (`keymap.ListenControl`): `slot` is the optional that holds it, so stopping
/// listening is making it null.
pub fn control(slot: *?Listening) keymap.ListenControl {
    return .{ .ctx = slot, .status = slotStatus, .drop = slotDrop, .allow = slotAllow, .stop = slotStop, .review = slotReview, .diff = slotDiff };
}

fn slotStatus(ctx: *anyopaque, names: []u8) keymap.status.Listener {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    return if (l.*) |*live| live.status(names) else .{};
}

fn slotDrop(ctx: *anyopaque) usize {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    return if (l.*) |*live| live.dropAll() else 0;
}

fn slotAllow(ctx: *anyopaque) void {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    if (l.*) |*live| live.allow();
}

fn slotStop(ctx: *anyopaque) void {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    if (l.*) |*live| {
        live.deinit();
        l.* = null;
    }
}

fn slotReview(ctx: *anyopaque, rt: *editor.Runtime, what: keymap.Review, id: u32, out: []u8) []const u8 {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    return if (l.*) |*live| live.review(rt, what, id, out) else "not listening";
}

fn slotDiff(ctx: *anyopaque, rt: *editor.Runtime, gpa: std.mem.Allocator) ?keymap.Diff {
    const l: *?Listening = @ptrCast(@alignCast(ctx));
    return if (l.*) |*live| live.diff(rt, gpa) else null;
}

/// Starts listening into `slot` under `$XDG_RUNTIME_DIR` (which must be an absolute path), the way every host does. Returns a note for the person (owned by `gpa`): where it
/// listens, or why it does not (and `slot` stays null then); null when there is nothing to say.
pub fn begin(slot: *?Listening, gpa: std.mem.Allocator, io: std.Io, environ_map: *const std.process.Environ.Map, root: []const u8, post_ctx: *anyopaque, post: *const fn (ctx: *anyopaque) bool) ?[]u8 {
    const runtime_dir = environ_map.get("XDG_RUNTIME_DIR") orelse "";
    if (runtime_dir.len == 0 or runtime_dir[0] != '/') {
        return std.fmt.allocPrint(gpa, "not listening: XDG_RUNTIME_DIR is not set to an absolute path", .{}) catch null;
    }
    slot.* = @as(Listening, undefined); // the transport's threads hold its address: started in place
    var ignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    const global_ignore = globalIgnorePath(&ignore_buf, environ_map.get("XDG_CONFIG_HOME"), environ_map.get("HOME"));
    if (slot.*.?.start(gpa, io, runtime_dir, root, global_ignore, post_ctx, post)) |_| {
        return std.fmt.allocPrint(gpa, "listening: {s}", .{slot.*.?.socketPath()}) catch null;
    } else |err| {
        slot.* = null;
        return std.fmt.allocPrint(gpa, "not listening: {s}", .{@errorName(err)}) catch null;
    }
}

/// Where git's global ignore file is by default: `$XDG_CONFIG_HOME/git/ignore`, else `$HOME/.config/git/ignore` (written into `buf`); null when neither variable gives an absolute
/// directory. A `core.excludesFile` in a git config is not read.
pub fn globalIgnorePath(buf: []u8, xdg_config_home: ?[]const u8, home: ?[]const u8) ?[]const u8 {
    if (xdg_config_home) |x| if (x.len > 0 and x[0] == '/') return std.fmt.bufPrint(buf, "{s}/git/ignore", .{std.mem.trimEnd(u8, x, "/")}) catch null;
    if (home) |h| if (h.len > 0 and h[0] == '/') return std.fmt.bufPrint(buf, "{s}/.config/git/ignore", .{std.mem.trimEnd(u8, h, "/")}) catch null;
    return null;
}

test "git's global ignore file: XDG_CONFIG_HOME first, then HOME, and only an absolute directory" {
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("/cfg/git/ignore", globalIgnorePath(&buf, "/cfg", "/home/u").?);
    try std.testing.expectEqualStrings("/cfg/git/ignore", globalIgnorePath(&buf, "/cfg/", "/home/u").?);
    try std.testing.expectEqualStrings("/home/u/.config/git/ignore", globalIgnorePath(&buf, null, "/home/u").?);
    try std.testing.expectEqualStrings("/home/u/.config/git/ignore", globalIgnorePath(&buf, "", "/home/u").?);
    try std.testing.expectEqualStrings("/home/u/.config/git/ignore", globalIgnorePath(&buf, "relative", "/home/u").?);
    try std.testing.expect(globalIgnorePath(&buf, null, null) == null);
    try std.testing.expect(globalIgnorePath(&buf, null, "relative") == null);
}

test "the review text lists each edit's removed and added lines, tabs spread, and says when it cuts" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    var old = "a\n\tb\n".*;
    var new = "x\r\n".*;
    var edits = [_]listen.proposals.Edit{.{ .old = &old, .new = &new, .tag = 1 }};
    var name = "oc".*;
    var summary = "why".*;
    try diffText(&text, gpa, .{ .id = 3, .session = 1, .name = &name, .buffer = 1, .state = .pending, .summary = &summary, .created_ms = 0, .edits = &edits });
    try std.testing.expectEqualStrings("@ #3 oc: why\n@@ edit 1 of 1\n-a\n-    b\n+x\n", text.items);
}
