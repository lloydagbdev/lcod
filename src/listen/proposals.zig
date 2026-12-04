//! The proposals a peer has made and the user has not decided yet (`docs/design-listen-write.md`): host state next to the sessions in the `Hub`. A proposal is a set of
//! replacements to one buffer, each "this exact text becomes that text". Nothing in a proposal changes a buffer: only `accept` does, and only the host calls it (after the user
//! reviewed it); no op of a peer reaches it.
//!
//! While a proposal is pending its ranges are anchors in the buffer (`Runtime.setAnchors`), so the user's typing moves them. The anchors are a cache: `sync` rewrites them
//! from the pending proposals, and a proposal whose anchor is gone, or whose text under an anchor is no longer the text it named, is `conflicted`. `accept` compares the text
//! again before it applies anything, so it is safe whatever happened to the anchors.
//!
//! The functions take the hub that owns the store (`hub.proposals`), because they tell the proposer through the hub's event sequence.
const std = @import("std");
const editor = @import("editor");
const hub_mod = @import("hub.zig");

const Hub = hub_mod.Hub;

/// The most replacements in one proposal.
pub const max_edits: usize = 64;
/// The most bytes in one proposal (all its `old` and `new` text, and the summary): a change bigger than this is not one a person reviews.
pub const max_proposal_bytes: usize = 256 * 1024;
/// The longest summary (the agent's own words about the change): shown to the user labelled as the agent's.
pub const max_summary_bytes: usize = 200;
/// The most pending proposals one session may have, and all sessions together, and the most bytes the pending ones may hold together.
pub const max_pending_per_session: usize = 8;
pub const max_pending: usize = 32;
pub const max_pending_bytes: usize = 1024 * 1024;
/// How long a proposal waits for the user before it expires, in milliseconds (against `Hub.now_ms`).
pub const ttl_ms: i64 = 15 * 60 * 1000;
/// The most decided proposals kept to answer "what became of it" (the oldest go first); pending ones are never dropped for this.
pub const max_finished: usize = 64;
/// The biggest buffer a proposal is searched in: `old` is found by reading the whole text.
pub const max_search_bytes: usize = 8 * 1024 * 1024;

pub const State = enum { pending, accepted, rejected, conflicted, expired, withdrawn };

/// One replacement: `old` is the text that was there when the proposal came (and must still be there to accept), `new` what it becomes. `tag` names its anchor in the buffer.
pub const Edit = struct { old: []u8, new: []u8, tag: u32 };

pub const Proposal = struct {
    /// 1, 2, ...: never reused in a hub's life.
    id: u32,
    /// The session that proposed it, and its name when it did (a copy: the review shows who, also after the session left).
    session: u32,
    name: []u8,
    /// The buffer's id as the protocol says it.
    buffer: u32,
    state: State,
    summary: []u8,
    /// `Hub.now_ms` when it came.
    created_ms: i64,
    /// In the order they were given.
    edits: []Edit,
};

pub const Store = struct {
    items: std.ArrayList(Proposal) = .empty,
    next_id: u32 = 1,
    next_tag: u32 = 1,

    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        for (store.items.items) |p| freeProposal(gpa, p);
        store.items.deinit(gpa);
    }
};

fn freeProposal(gpa: std.mem.Allocator, p: Proposal) void {
    gpa.free(p.name);
    gpa.free(p.summary);
    for (p.edits) |e| {
        gpa.free(e.old);
        gpa.free(e.new);
    }
    gpa.free(p.edits);
}

/// What a peer sends for one replacement.
pub const Draft = struct { old: []const u8, new: []const u8 };

/// Where one `old` was found in the text.
const Range = struct { start: usize, end: usize };

fn freeEdits(gpa: std.mem.Allocator, edits: []const Edit) void {
    for (edits) |e| {
        gpa.free(e.old);
        gpa.free(e.new);
    }
}

/// The anchor of `tag`, or null when an edit made it empty or replaced it whole.
fn findAnchor(list: []const editor.Anchor, tag: u32) ?editor.Anchor {
    for (list) |a| {
        if (a.tag == tag) return a;
    }
    return null;
}

pub const AddError = error{
    /// The buffer is not open, or not shared with peers (the same answer for both), or the proposal's session is no longer attached.
    NoSuchBuffer,
    /// No replacement, or one whose `old` is empty.
    Empty,
    /// An `old` is not in the text.
    NotFound,
    /// An `old` is in the text more than once (overlapping occurrences count): the peer adds context.
    Ambiguous,
    /// Two replacements cover some of the same bytes.
    Overlap,
    /// More than `max_edits` replacements, more than `max_proposal_bytes`, a summary longer than `max_summary_bytes`, or a buffer bigger than `max_search_bytes`.
    TooBig,
    /// A cap on what is pending (`max_pending_per_session`, `max_pending`, `max_pending_bytes`).
    TooMany,
    OutOfMemory,
};

/// Makes a pending proposal of `drafts` to buffer `buffer` from session `session` (which must be attached), and returns its number. Each `old` is searched for in the buffer
/// as it is now and must be found exactly once; the ranges found become anchors (`Runtime.setAnchors`, added to the ones other pending proposals of the buffer have, at the
/// places the user's typing has moved them to). The text, the carets and the version of the buffer do not change. Checks, in this order: the buffer, `Empty`, `TooBig`,
/// `NotFound` / `Ambiguous` / `Overlap`, then the caps (`TooMany`). On an error nothing is kept. `Hub.shared` is not asked here: the op does it.
pub fn add(hub: *Hub, rt: *editor.Runtime, session: u32, buffer: u32, drafts: []const Draft, summary: []const u8) AddError!u32 {
    const gpa = hub.gpa;
    const bid: editor.BufferId = @fromBackingInt(buffer);
    if (rt.versionOf(bid) == null) return error.NoSuchBuffer;
    // the op has checked who may propose; a session that left in between has no name to keep
    const sess = hub.session(session) orelse return error.NoSuchBuffer;

    if (drafts.len == 0) return error.Empty;
    for (drafts) |d| {
        if (d.old.len == 0) return error.Empty;
    }
    if (drafts.len > max_edits) return error.TooBig;
    var text_bytes: usize = 0;
    for (drafts) |d| {
        text_bytes = std.math.add(usize, text_bytes, d.old.len) catch return error.TooBig;
        text_bytes = std.math.add(usize, text_bytes, d.new.len) catch return error.TooBig;
    }
    if (text_bytes > max_proposal_bytes) return error.TooBig;
    if (summary.len > max_summary_bytes) return error.TooBig;
    const whole_bytes = std.math.add(usize, text_bytes, summary.len) catch return error.TooBig;
    if (whole_bytes > max_proposal_bytes) return error.TooBig;

    // The whole text, when it is small enough to search: a buffer past the limit is refused before it is held in memory.
    const got = (try rt.readBytes(gpa, bid, 0, max_search_bytes)) orelse return error.NoSuchBuffer;
    defer gpa.free(got.text);
    if (got.total_bytes > max_search_bytes) return error.TooBig;
    const text = got.text;

    // each `old` exactly once, overlapping occurrences counting: `aa` in `aaa` is twice
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(gpa);
    try ranges.ensureTotalCapacity(gpa, drafts.len);
    for (drafts) |d| {
        var first: usize = 0;
        var seen: usize = 0;
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, d.old)) |at| {
            if (seen == 0) first = at;
            seen += 1;
            if (seen > 1) return error.Ambiguous;
            from = at + 1;
        }
        if (seen == 0) return error.NotFound;
        ranges.appendAssumeCapacity(.{ .start = first, .end = first + d.old.len });
    }
    for (ranges.items, 0..) |a, i| {
        for (ranges.items[i + 1 ..]) |b| {
            if (a.start < b.end and b.start < a.end) return error.Overlap;
        }
    }

    // the caps on what is pending: this one counts too
    var mine: usize = 0;
    var pending: usize = 0;
    var pending_bytes: usize = 0;
    for (hub.proposals.items.items) |p| {
        if (p.state != .pending) continue;
        pending += 1;
        if (p.session == session) mine += 1;
        for (p.edits) |e| pending_bytes +|= e.old.len + e.new.len;
    }
    if (mine >= max_pending_per_session or pending >= max_pending) return error.TooMany;
    if (pending_bytes +| text_bytes > max_pending_bytes) return error.TooMany;

    // everything is checked: only now are the copies made and the numbers used
    const name = try gpa.dupe(u8, sess.name);
    var name_owned = true;
    errdefer if (name_owned) gpa.free(name);
    const sum = try gpa.dupe(u8, summary);
    var sum_owned = true;
    errdefer if (sum_owned) gpa.free(sum);

    var built: std.ArrayList(Edit) = .empty;
    defer built.deinit(gpa);
    errdefer freeEdits(gpa, built.items);
    try built.ensureTotalCapacity(gpa, drafts.len);
    const first_tag = hub.proposals.next_tag;
    for (drafts, 0..) |d, i| {
        const old = try gpa.dupe(u8, d.old);
        const new = gpa.dupe(u8, d.new) catch |e| {
            gpa.free(old);
            return e;
        };
        built.appendAssumeCapacity(.{ .old = old, .new = new, .tag = first_tag +% @as(u32, @intCast(i)) });
    }
    const edits = try built.toOwnedSlice(gpa);
    var edits_owned = true;
    errdefer if (edits_owned) {
        freeEdits(gpa, edits);
        gpa.free(edits);
    };

    const id = hub.proposals.next_id;
    try hub.proposals.items.append(gpa, .{
        .id = id,
        .session = session,
        .name = name,
        .buffer = buffer,
        .state = .pending,
        .summary = sum,
        .created_ms = hub.now_ms,
        .edits = edits,
    });
    // the store owns them now; if a later step fails, take the proposal back and free it
    name_owned = false;
    sum_owned = false;
    edits_owned = false;
    errdefer {
        const dropped = hub.proposals.items.pop().?;
        freeProposal(gpa, dropped);
    }

    // the anchors of the other pending proposals are where the user's typing has moved them to: kept, and the new ranges added
    const current = (try rt.anchors(gpa, bid)) orelse return error.NoSuchBuffer;
    defer gpa.free(current);
    var list: std.ArrayList(editor.Anchor) = .empty;
    defer list.deinit(gpa);
    try list.ensureTotalCapacity(gpa, current.len + ranges.items.len);
    list.appendSliceAssumeCapacity(current);
    for (ranges.items, edits) |r, e| list.appendAssumeCapacity(.{ .start = r.start, .end = r.end, .tag = e.tag });
    rt.setAnchors(bid, list.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.NoSuchBuffer,
    };

    hub.proposals.next_id +%= 1;
    hub.proposals.next_tag +%= @as(u32, @intCast(drafts.len));
    return id;
}

/// Brings the proposals up to date with the buffers and the clock; the host calls it once per turn (`Hub.observe` does) and the ops call it before they answer.
/// - A pending proposal older than `ttl_ms` (against `hub.now_ms`) is `expired`, and its proposer is told (`proposal_expired`).
/// - A pending proposal whose session is no longer attached is `withdrawn`, silently.
/// - A pending proposal for a buffer that is gone or no longer shared, or one of whose edits has no anchor any more, or whose text under an anchor differs from `old`, is
///   `conflicted`, and its proposer is told (`proposal_conflicted`).
/// - The anchors of every buffer that has or had a pending proposal are rewritten from the pending ones, so a decided proposal leaves none behind.
/// - Decided proposals beyond `max_finished` are forgotten, oldest first.
pub fn sync(hub: *Hub, rt: *editor.Runtime) std.mem.Allocator.Error!void {
    if (hub.proposals.items.items.len == 0) return;
    const gpa = hub.gpa;

    var any_pending = false;
    for (hub.proposals.items.items) |p| {
        if (p.state == .pending) {
            any_pending = true;
            break;
        }
    }

    if (any_pending) {
        // the buffers whose anchors are rewritten at the end: those with a pending proposal now, also if it is decided below
        var touched: std.ArrayList(u32) = .empty;
        defer touched.deinit(gpa);
        for (hub.proposals.items.items) |p| {
            if (p.state != .pending) continue;
            var seen = false;
            for (touched.items) |b| {
                if (b == p.buffer) {
                    seen = true;
                    break;
                }
            }
            if (!seen) try touched.append(gpa, p.buffer);
        }

        const infos = try rt.buffers(gpa);
        defer gpa.free(infos);

        for (hub.proposals.items.items) |*p| {
            if (p.state != .pending) continue;
            if (hub.now_ms - p.created_ms > ttl_ms) {
                p.state = .expired;
                try tell(hub, .proposal_expired, p, null);
                continue;
            }
            if (hub.session(p.session) == null) {
                p.state = .withdrawn;
                continue;
            }
            const bid: editor.BufferId = @fromBackingInt(p.buffer);
            var info: ?editor.BufferInfo = null;
            for (infos) |b| {
                if (@backingInt(b.id) == p.buffer) {
                    info = b;
                    break;
                }
            }
            var stale = true;
            if (info) |bi| {
                if (hub.shared(rt, bi.path)) stale = !try editsStillMatch(rt, gpa, bid, p.edits);
            }
            if (stale) {
                p.state = .conflicted;
                try tell(hub, .proposal_conflicted, p, null);
            }
        }

        for (touched.items) |buffer| try rewriteAnchors(hub, rt, buffer);
    }

    forgetFinished(hub, gpa);
}

/// Tells `p`'s proposer what became of it; `version` is set for an accepted one, whose buffer changed.
fn tell(hub: *Hub, kind: hub_mod.EventKind, p: *const Proposal, version: ?u64) std.mem.Allocator.Error!void {
    try hub.push(.{ .seq = 0, .kind = kind, .proposal = p.id, .session = p.session, .buffer = p.buffer, .version = version });
}

/// Whether every edit still has an anchor whose text is the `old` it named.
fn editsStillMatch(rt: *const editor.Runtime, gpa: std.mem.Allocator, bid: editor.BufferId, edits: []const Edit) std.mem.Allocator.Error!bool {
    const list = (try rt.anchors(gpa, bid)) orelse return false;
    defer gpa.free(list);
    for (edits) |e| {
        const a = findAnchor(list, e.tag) orelse return false;
        const got = (try rt.readBytes(gpa, bid, a.start, a.end)) orelse return false;
        defer gpa.free(got.text);
        if (!std.mem.eql(u8, got.text, e.old)) return false;
    }
    return true;
}

/// Sets the buffer's anchors from its still-pending proposals, at the places they are now: none for a buffer with nothing pending, and nothing for one that is gone.
fn rewriteAnchors(hub: *Hub, rt: *editor.Runtime, buffer: u32) std.mem.Allocator.Error!void {
    const gpa = hub.gpa;
    const bid: editor.BufferId = @fromBackingInt(buffer);
    const current = try rt.anchors(gpa, bid);
    defer if (current) |c| gpa.free(c);
    var list: std.ArrayList(editor.Anchor) = .empty;
    defer list.deinit(gpa);
    if (current) |anchors| {
        for (hub.proposals.items.items) |p| {
            if (p.state != .pending or p.buffer != buffer) continue;
            for (p.edits) |e| {
                if (findAnchor(anchors, e.tag)) |a| try list.append(gpa, a);
            }
        }
    }
    rt.setAnchors(bid, list.items) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // a buffer that is not open has nothing to anchor; its proposals were conflicted above
        else => {},
    };
}

/// Drops the oldest decided proposals beyond `max_finished`; a pending one is never dropped for this.
fn forgetFinished(hub: *Hub, gpa: std.mem.Allocator) void {
    var decided: usize = 0;
    for (hub.proposals.items.items) |p| {
        if (p.state != .pending) decided += 1;
    }
    var k: usize = 0;
    while (decided > max_finished and k < hub.proposals.items.items.len) {
        if (hub.proposals.items.items[k].state == .pending) {
            k += 1;
            continue;
        }
        const gone = hub.proposals.items.orderedRemove(k);
        freeProposal(gpa, gone);
        decided -= 1;
    }
}

fn findMut(hub: *Hub, id: u32) ?*Proposal {
    for (hub.proposals.items.items) |*p| {
        if (p.id == id) return p;
    }
    return null;
}

/// Marks a pending proposal conflicted, tells its proposer and leaves its anchors behind.
fn conflict(hub: *Hub, rt: *editor.Runtime, p: *Proposal) std.mem.Allocator.Error!void {
    p.state = .conflicted;
    try tell(hub, .proposal_conflicted, p, null);
    try rewriteAnchors(hub, rt, p.buffer);
}

fn editLessThan(_: void, a: editor.Edit, b: editor.Edit) bool {
    return a.start < b.start;
}

pub const AcceptError = error{
    /// No such proposal, or it is not pending any more.
    NotPending,
    /// The text under an anchor is not what the proposal named (it is `conflicted` now, and its proposer is told). Nothing was applied.
    Conflicted,
    OutOfMemory,
};

/// The user accepted proposal `id`: applies all its edits to the buffer as one change (`Runtime.applyEdits`, author = the proposer's session number, at the anchors' current
/// places), marks it `accepted` and tells the proposer (`proposal_accepted`, with the buffer's new version). It first runs `sync`, then compares the text under every anchor
/// with `old`: any difference, a missing anchor, or a buffer that is gone is `Conflicted`, and nothing is applied. `NotPending` is for a proposal that was not pending when
/// `accept` was called (decided, or conflicted by an earlier `sync`); `Conflicted` for one that was pending then and that `accept`'s own `sync` or comparison found stale. Afterwards `sync` runs again (the other proposals of the
/// buffer are checked against the new text). Only the host calls this, after the user chose.
pub fn accept(hub: *Hub, rt: *editor.Runtime, id: u32) AcceptError!void {
    const gpa = hub.gpa;
    {
        const now = find(hub, id) orelse return error.NotPending;
        if (now.state != .pending) return error.NotPending;
    }
    try sync(hub, rt);
    const p = findMut(hub, id) orelse return error.Conflicted;
    if (p.state != .pending) return error.Conflicted;
    const bid: editor.BufferId = @fromBackingInt(p.buffer);

    if (rt.versionOf(bid) == null) {
        try conflict(hub, rt, p);
        return error.Conflicted;
    }
    if (!try editsStillMatch(rt, gpa, bid, p.edits)) {
        try conflict(hub, rt, p);
        return error.Conflicted;
    }

    const anchors = (try rt.anchors(gpa, bid)) orelse {
        try conflict(hub, rt, p);
        return error.Conflicted;
    };
    defer gpa.free(anchors);
    var list: std.ArrayList(editor.Edit) = .empty;
    defer list.deinit(gpa);
    try list.ensureTotalCapacity(gpa, p.edits.len);
    for (p.edits) |e| {
        const a = findAnchor(anchors, e.tag) orelse {
            try conflict(hub, rt, p);
            return error.Conflicted;
        };
        list.appendAssumeCapacity(.{ .start = a.start, .end = a.end, .text = e.new });
    }
    std.mem.sort(editor.Edit, list.items, {}, editLessThan);

    rt.applyEdits(bid, list.items, p.session) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // the text moved under the anchors in a way the comparison did not see, or the buffer went away: nothing was applied
        error.InvalidEdit, error.NoSuchBuffer => {
            try conflict(hub, rt, p);
            return error.Conflicted;
        },
    };

    p.state = .accepted;
    try tell(hub, .proposal_accepted, p, rt.versionOf(bid));
    // the other proposals of the buffer are checked against the text this one made
    try sync(hub, rt);
}

/// The user rejected proposal `id`: it is `rejected`, its anchors go, and its proposer is told (`proposal_rejected`). `error.NotPending` for one that is not pending.
pub fn reject(hub: *Hub, rt: *editor.Runtime, id: u32) error{ NotPending, OutOfMemory }!void {
    const p = findMut(hub, id) orelse return error.NotPending;
    if (p.state != .pending) return error.NotPending;
    p.state = .rejected;
    try tell(hub, .proposal_rejected, p, null);
    try rewriteAnchors(hub, rt, p.buffer);
}

/// The proposer takes proposal `id` back: `withdrawn`, its anchors go, nobody is told (the proposer knows). `error.NotFound` for a number that is not this session's (one
/// session never learns another's proposals exist), `error.NotPending` for one already decided.
pub fn withdraw(hub: *Hub, rt: *editor.Runtime, session: u32, id: u32) error{ NotFound, NotPending, OutOfMemory }!void {
    const p = findMut(hub, id) orelse return error.NotFound;
    // a proposal of another session is as if it did not exist
    if (p.session != session) return error.NotFound;
    if (p.state != .pending) return error.NotPending;
    p.state = .withdrawn;
    try rewriteAnchors(hub, rt, p.buffer);
}

/// Proposal `id`, pending or decided, or null.
pub fn find(hub: *const Hub, id: u32) ?*const Proposal {
    for (hub.proposals.items.items) |*p| {
        if (p.id == id) return p;
    }
    return null;
}

/// How many proposals are pending (the user's `PROPOSALS n`).
pub fn pendingCount(hub: *const Hub) usize {
    var n: usize = 0;
    for (hub.proposals.items.items) |p| {
        if (p.state == .pending) n += 1;
    }
    return n;
}
