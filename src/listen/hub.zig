//! What a listener keeps between requests, for all the peers of one editor: who is attached (sessions) and what happened (the event sequence). It is host state: the core
//! (`editor.Runtime`) knows no session. A host owns one `Hub` per editor, gives each connection a `Peer`, and calls `observe` once per turn of its loop, before
//! `Ui.reportEvents` clears the runtime's events (the same rule as `embed_core.Events.capture`).
const std = @import("std");
const editor = @import("editor");
const access = @import("access.zig");
const vcs = @import("vcs");
const proposals_mod = @import("proposals.zig");

/// The most sessions at once. Each is a connection somebody opened: a stuck or hostile client must not be able to fill the editor with them.
pub const max_sessions: usize = 16;

/// The longest name a session may give itself (it is shown to the user, in a list and in events).
pub const max_name_bytes: usize = 64;

/// The most events kept. A peer that falls further behind is told (`dropped`) and re-reads what it cares about.
pub const max_events: usize = 256;

pub const SessionKind = enum { agent, script, ui };

pub const Session = struct {
    id: u32,
    /// Owned by the hub.
    name: []u8,
    kind: SessionKind,
};

/// One connection's place in the hub: null until it says who it is (`session`).
pub const Peer = struct {
    session: ?u32 = null,
};

pub const EventKind = enum {
    opened,
    closed,
    /// The text changed: the peer asks for it again (`read`). One per buffer per `observe` at most, and an older unread one of the same buffer is replaced.
    changed,
    diagnostics_changed,
    saved,
    reloaded,
    conflict,
    deleted,
    failed,
    session_joined,
    session_left,
    /// What became of a proposal (`proposals.zig`): told to the session that made it, and to nobody else (`Event.session`).
    proposal_accepted,
    proposal_rejected,
    proposal_conflicted,
    proposal_expired,
    /// A mark was added, removed or changed (its note, status or author), by anyone: told once per `observe` at most, and an older unread one is replaced. The peer
    /// reads `marks` again (a digest of the marks decides, `Hub.marks_digest`).
    marks_changed,
};

pub const Event = struct {
    /// 1, 2, ...: the order they happened in. A peer remembers the last it saw.
    seq: u64,
    kind: EventKind,
    buffer: ?u32 = null,
    version: ?u64 = null,
    /// `failed` only: the tag names of `editor.Event.Op` and `Reason`.
    op: ?[]const u8 = null,
    reason: ?[]const u8 = null,
    /// `session_joined` and `session_left`: the session's name. Owned by the hub.
    name: ?[]u8 = null,
    /// The `proposal_*` events: the proposal's number.
    proposal: ?u32 = null,
    /// When set, only this session is told the event (`events` leaves it out of every other session's answer). The `proposal_*` events set it; the others are for everyone.
    session: ?u32 = null,
};

/// What `observe` remembers of a buffer, to say what changed since the last turn.
const Known = struct {
    id: u32,
    version: u64,
    /// A digest of the diagnostics the buffer had (`diagnosticsDigest`).
    diagnostics: u64,
};

pub const Hub = struct {
    gpa: std.mem.Allocator,
    sessions: std.ArrayList(Session) = .empty,
    next_session: u32 = 1,
    ring: std.ArrayList(Event) = .empty,
    /// The `seq` of the newest event, 0 before any.
    last_seq: u64 = 0,
    /// The newest `seq` that was dropped for want of room (not one that was replaced by a newer event of its kind): a peer whose `since` is older was not told everything.
    evicted_upto: u64 = 0,
    known: std.ArrayList(Known) = .empty,
    /// The first `observe` only learns what is open: a hub that starts with buffers already open does not call them opened.
    seeded: bool = false,
    /// How many of the runtime's events `observe` has copied: the runtime keeps them until a host clears them (`Ui.reportEvents`), and a second look before that must not
    /// tell the same ones again. A list shorter than this was cleared, and starts again.
    taken: usize = 0,
    /// Also keep to what git ignores out of what is shared (`vcs.checker`): off until the host turns it on, since a runtime's root is often inside some other repository (the tests').
    git_ignore: bool = false,
    /// How long the ignore files are trusted before they are looked at again, in milliseconds.
    ignore_recheck_ms: i64 = 1000,
    /// The user's global ignore file, absolute, when the host knows it (`XDG_CONFIG_HOME/git/ignore`, `~/.config/git/ignore`). Owned.
    global_ignore: ?[]u8 = null,
    /// Made when first needed, for the root of the runtime it is asked about.
    checker: ?vcs.checker.Checker = null,
    /// A digest of the marks the runtime had at the last `observe` (`marksDigest`): a changed one is a `marks_changed` event. 0 when there were none.
    marks_digest: u64 = 0,
    /// The proposals peers have made and the user has not decided (`proposals.zig`).
    proposals: proposals_mod.Store = .{},
    /// The host's clock, in milliseconds from any fixed point, set before each turn and before serving a request: the core has no clock and neither has this module. Only the
    /// life of a proposal (`proposals.ttl_ms`) reads it.
    now_ms: i64 = 0,

    pub fn init(gpa: std.mem.Allocator) Hub {
        return .{ .gpa = gpa };
    }

    pub fn deinit(hub: *Hub) void {
        for (hub.sessions.items) |s| hub.gpa.free(s.name);
        hub.sessions.deinit(hub.gpa);
        for (hub.ring.items) |e| if (e.name) |n| hub.gpa.free(n);
        hub.ring.deinit(hub.gpa);
        hub.known.deinit(hub.gpa);
        if (hub.checker) |*c| c.deinit();
        if (hub.global_ignore) |g| hub.gpa.free(g);
        hub.proposals.deinit(hub.gpa);
    }

    /// Names the user's global ignore file (see `global_ignore`), before the first question.
    pub fn setGlobalIgnore(hub: *Hub, path: []const u8) std.mem.Allocator.Error!void {
        const copy = try hub.gpa.dupe(u8, path);
        if (hub.global_ignore) |old| hub.gpa.free(old);
        hub.global_ignore = copy;
        if (hub.checker) |*c| c.deinit();
        hub.checker = null;
    }

    /// Whether a buffer whose file is at `path` is shared with peers: the rule of `access.readable` (inside the root, no secret name) and, when `git_ignore` is on, not ignored
    /// by git. A buffer with no file is the user's typing, and shared.
    pub fn shared(hub: *Hub, rt: *const editor.Runtime, path: ?[]const u8) bool {
        if (!access.readable(rt, path)) return false;
        if (!hub.git_ignore) return true;
        const abs = path orelse return true;
        if (hub.checker == null) {
            hub.checker = vcs.checker.Checker.init(hub.gpa, rt.io, rt.root, hub.global_ignore) catch return true;
        }
        const c = &hub.checker.?;
        c.recheck_ms = hub.ignore_recheck_ms;
        return !c.isIgnored(abs);
    }

    /// Adds a session for `peer` and tells the others. `error.TooManySessions` when `max_sessions` are attached.
    pub fn join(hub: *Hub, peer: *Peer, name: []const u8, kind: SessionKind) error{ TooManySessions, OutOfMemory }!u32 {
        if (hub.sessions.items.len >= max_sessions) return error.TooManySessions;
        const mine = try hub.gpa.dupe(u8, name);
        errdefer hub.gpa.free(mine);
        const told = try hub.gpa.dupe(u8, name);
        const id = hub.next_session;
        try hub.sessions.append(hub.gpa, .{ .id = id, .name = mine, .kind = kind });
        errdefer _ = hub.sessions.pop();
        try hub.push(.{ .seq = 0, .kind = .session_joined, .name = told });
        hub.next_session +%= 1;
        peer.session = id;
        return id;
    }

    /// Removes the session of `peer` (a closed connection) and tells the others. A peer with none does nothing.
    pub fn leave(hub: *Hub, peer: *Peer) void {
        const id = peer.session orelse return;
        peer.session = null;
        for (hub.sessions.items, 0..) |s, at| {
            if (s.id != id) continue;
            // the news is the name, which the session's own copy is about to be freed with
            if (hub.gpa.dupe(u8, s.name)) |told| {
                hub.push(.{ .seq = 0, .kind = .session_left, .name = told }) catch {};
            } else |_| {}
            hub.gpa.free(s.name);
            _ = hub.sessions.orderedRemove(at);
            return;
        }
    }

    /// Looks at the runtime and turns what changed since the last call into events: buffers opened and closed, texts changed, diagnostics changed, and the runtime's own events
    /// (a save, a reload, a conflict, a deletion, a failed command). Call it once per turn, before `Ui.reportEvents` clears the runtime's events.
    pub fn observe(hub: *Hub, rt: *editor.Runtime) std.mem.Allocator.Error!void {
        const gpa = hub.gpa;
        const infos = try rt.buffers(gpa);
        defer gpa.free(infos);

        // a buffer that is not shared (`access.zig`) is not there for a peer: no event is told of it, and one that stops or starts being shared (saved under another name) is
        // closed or opened
        const was_seeded = hub.seeded;
        if (!hub.seeded) {
            for (infos) |b| {
                if (!hub.shared(rt, b.path)) continue;
                try hub.known.append(gpa, .{ .id = @backingInt(b.id), .version = b.version, .diagnostics = try diagnosticsDigest(rt, gpa, b.id) });
            }
            hub.seeded = true;
        } else {
            // closed: what was known and is not open now
            var k: usize = 0;
            while (k < hub.known.items.len) {
                const id = hub.known.items[k].id;
                var open = false;
                for (infos) |b| {
                    if (@backingInt(b.id) == id and hub.shared(rt, b.path)) open = true;
                }
                if (open) {
                    k += 1;
                    continue;
                }
                _ = hub.known.orderedRemove(k);
                try hub.push(.{ .seq = 0, .kind = .closed, .buffer = id });
            }
            for (infos) |b| {
                if (!hub.shared(rt, b.path)) continue;
                const id: u32 = @backingInt(b.id);
                const digest = try diagnosticsDigest(rt, gpa, b.id);
                var at: ?usize = null;
                for (hub.known.items, 0..) |kn, n| {
                    if (kn.id == id) at = n;
                }
                const n = at orelse {
                    try hub.known.append(gpa, .{ .id = id, .version = b.version, .diagnostics = digest });
                    try hub.push(.{ .seq = 0, .kind = .opened, .buffer = id, .version = b.version });
                    continue;
                };
                if (hub.known.items[n].version != b.version) {
                    hub.known.items[n].version = b.version;
                    try hub.push(.{ .seq = 0, .kind = .changed, .buffer = id, .version = b.version });
                }
                if (hub.known.items[n].diagnostics != digest) {
                    hub.known.items[n].diagnostics = digest;
                    try hub.push(.{ .seq = 0, .kind = .diagnostics_changed, .buffer = id, .version = b.version });
                }
            }
        }

        // marks (of open buffers and of the store) are one thing for every peer: a digest says whether any was added, changed or removed. The first
        // look only learns it, so a hub that starts with marks already there does not tell them as new.
        var marks_arena: std.heap.ArenaAllocator = .init(gpa);
        defer marks_arena.deinit();
        const marks_digest = try marksDigest(rt, marks_arena.allocator());
        if (!was_seeded) {
            hub.marks_digest = marks_digest;
        } else if (marks_digest != hub.marks_digest) {
            hub.marks_digest = marks_digest;
            try hub.push(.{ .seq = 0, .kind = .marks_changed });
        }

        const held = rt.events();
        if (held.len < hub.taken) hub.taken = 0;
        const fresh = held[hub.taken..];
        hub.taken = held.len;
        for (fresh) |e| switch (e) {
            .saved => |id| if (sharedId(hub, rt, infos, id)) try hub.push(.{ .seq = 0, .kind = .saved, .buffer = @backingInt(id) }),
            .reloaded => |id| if (sharedId(hub, rt, infos, id)) try hub.push(.{ .seq = 0, .kind = .reloaded, .buffer = @backingInt(id) }),
            .conflict => |id| if (sharedId(hub, rt, infos, id)) try hub.push(.{ .seq = 0, .kind = .conflict, .buffer = @backingInt(id) }),
            .deleted => |id| if (sharedId(hub, rt, infos, id)) try hub.push(.{ .seq = 0, .kind = .deleted, .buffer = @backingInt(id) }),
            .failed => |f| if (f.id == null or sharedId(hub, rt, infos, f.id.?)) try hub.push(.{
                .seq = 0,
                .kind = .failed,
                .buffer = if (f.id) |id| @backingInt(id) else null,
                .op = @tagName(f.op),
                .reason = @tagName(f.reason),
            }),
        };
        // last, so a proposal that the turn's changes made stale is told in the same turn
        try proposals_mod.sync(hub, rt);
    }

    /// Appends an event, giving it the next number. A `changed` or `diagnostics_changed` replaces the older one of the same buffer that is still held (a peer that has not
    /// read it is told once, with the newest version); when the sequence is full the oldest goes and is remembered (`evicted_upto`). Takes the event's `name`.
    pub fn push(hub: *Hub, event: Event) std.mem.Allocator.Error!void {
        var ev = event;
        errdefer if (ev.name) |n| hub.gpa.free(n);
        if (ev.kind == .changed or ev.kind == .diagnostics_changed or ev.kind == .marks_changed) {
            for (hub.ring.items, 0..) |old, at| {
                if (old.kind == ev.kind and old.buffer == ev.buffer) {
                    _ = hub.ring.orderedRemove(at);
                    break;
                }
            }
        }
        if (hub.ring.items.len >= max_events) {
            const old = hub.ring.orderedRemove(0);
            hub.evicted_upto = old.seq;
            if (old.name) |n| hub.gpa.free(n);
        }
        ev.seq = hub.last_seq + 1;
        try hub.ring.append(hub.gpa, ev);
        hub.last_seq = ev.seq;
    }

    /// The session `id`, if it is attached.
    pub fn session(hub: *const Hub, id: u32) ?*const Session {
        for (hub.sessions.items) |*s| if (s.id == id) return s;
        return null;
    }
};

/// Whether the buffer `id` is open and shared with peers. One that is not open (closed in the same turn) is left out: it cannot be told which it was.
fn sharedId(hub: *Hub, rt: *const editor.Runtime, infos: []const editor.BufferInfo, id: editor.BufferId) bool {
    for (infos) |b| {
        if (b.id == id) return hub.shared(rt, b.path);
    }
    return false;
}

/// A number that is the same for the same marks and, as far as chance goes, not for different ones; 0 for none. What `observe` compares to tell that a
/// mark was added, changed or removed.
fn marksDigest(rt: *editor.Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error!u64 {
    const list = try rt.markList(arena);
    if (list.len == 0) return 0;
    var h = std.hash.Wyhash.init(0x6d61726b73);
    for (list) |m| {
        h.update(m.path);
        h.update(std.mem.asBytes(&m.line));
        h.update(m.note);
        const status: u8 = @backingInt(m.meta.status);
        h.update(&.{status});
        const author_kind: u8 = @backingInt(m.meta.author_kind);
        h.update(&.{author_kind});
        h.update(m.meta.author);
        const kind: u8 = @backingInt(m.meta.kind);
        h.update(&.{kind});
    }
    return h.final() | 1; // never 0: "none" is 0
}

/// A number that is the same for the same diagnostics and, as far as chance goes, not for different ones; 0 for none. What `observe` compares to tell that a server spoke.
fn diagnosticsDigest(rt: *const editor.Runtime, gpa: std.mem.Allocator, id: editor.BufferId) std.mem.Allocator.Error!u64 {
    const items = (try rt.diagnosticsOf(gpa, id)) orelse return 0;
    defer gpa.free(items);
    if (items.len == 0) return 0;
    var h = std.hash.Wyhash.init(0);
    for (items) |d| {
        h.update(std.mem.asBytes(&d.start));
        h.update(std.mem.asBytes(&d.end));
        h.update(&.{@backingInt(d.severity)});
        h.update(d.message);
    }
    return h.final() | 1; // never 0: "none" is 0
}
