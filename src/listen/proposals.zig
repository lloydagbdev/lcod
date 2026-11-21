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

pub const AddError = error{
    /// The buffer is not open, or not shared with peers (the same answer for both).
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
    _ = .{ hub, rt, session, buffer, drafts, summary };
    @panic("TODO");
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
    _ = rt;
    @panic("TODO");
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
    _ = .{ hub, rt, id };
    @panic("TODO");
}

/// The user rejected proposal `id`: it is `rejected`, its anchors go, and its proposer is told (`proposal_rejected`). `error.NotPending` for one that is not pending.
pub fn reject(hub: *Hub, rt: *editor.Runtime, id: u32) error{ NotPending, OutOfMemory }!void {
    _ = .{ hub, rt, id };
    @panic("TODO");
}

/// The proposer takes proposal `id` back: `withdrawn`, its anchors go, nobody is told (the proposer knows). `error.NotFound` for a number that is not this session's (one
/// session never learns another's proposals exist), `error.NotPending` for one already decided.
pub fn withdraw(hub: *Hub, rt: *editor.Runtime, session: u32, id: u32) error{ NotFound, NotPending, OutOfMemory }!void {
    _ = .{ hub, rt, session, id };
    @panic("TODO");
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
