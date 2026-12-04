//! The ops a session of kind `agent` has for proposing a change (`propose`, `proposals`, `withdraw`); the rules are in `proposals.zig` and `docs/design-listen-write.md`. A session
//! of another kind has none of them (`denied`). No op here changes a buffer: only the host's `proposals.accept` does.
//!
//! | op | payload | answer |
//! | --- | --- | --- |
//! | `propose` | `{buffer, edits: [{old, new}...], summary?}` | `{proposal, state: "pending", edits}`; `failed` with `no_such_buffer`, `empty`, `not_found`, `ambiguous`, `overlap`, `too_big`, `too_many` |
//! | `proposals` | `{state?}` | `{proposals: [{proposal, buffer, state, summary, edits, created}]}`: this session's own, oldest first |
//! | `withdraw` | `{proposal}` | `{}`; `failed` with `not_found` (also for another session's) or `not_pending` |
const std = @import("std");
const editor = @import("editor");
const payload = @import("payload.zig");
const hub_mod = @import("hub.zig");
const proposals = @import("proposals.zig");

const mp = payload.mp;
const ops = @import("ops.zig");

/// The listing entry of buffer `id` (its strings borrowed from the runtime until the next command), or null when it is not open.
fn infoOf(rt: *const editor.Runtime, gpa: std.mem.Allocator, id: editor.BufferId) std.mem.Allocator.Error!?editor.BufferInfo {
    const list = try rt.buffers(gpa);
    defer gpa.free(list);
    for (list) |b| {
        if (b.id == id) return b;
    }
    return null;
}

pub fn proposeOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    // a proposal that a turn already made stale is reported as stale, not as found
    try proposals.sync(hub, rt);
    const me = peer.session orelse return .no_session;

    var p = try payload.Payload.init(bytes);
    var buffer: ?u64 = null;
    var summary: []const u8 = "";
    var have_edits = false;
    // more replacements than a proposal may hold: the whole payload is still read, so a malformed one is answered as malformed and the buffer is checked first. An empty `old`
    // is still `empty`, as `add` says before it looks at the size.
    var too_big = false;
    var empty_old = false;
    var drafts: std.ArrayList(proposals.Draft) = .empty;
    defer drafts.deinit(gpa);
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "buffer")) {
            buffer = try p.uint();
        } else if (std.mem.eql(u8, k, "edits")) {
            const n = try p.arrayLen();
            if (drafts.items.len +| n > proposals.max_edits) too_big = true;
            try drafts.ensureTotalCapacity(gpa, @min(drafts.items.len +| n, proposals.max_edits));
            var i: usize = 0;
            while (i < n) : (i += 1) {
                var em = try p.mapValue();
                var old: ?[]const u8 = null;
                var new: ?[]const u8 = null;
                while (try em.key()) |ek| {
                    if (std.mem.eql(u8, ek, "old")) {
                        old = try em.str();
                    } else if (std.mem.eql(u8, ek, "new")) {
                        new = try em.str();
                    } else try em.skipValue();
                }
                try em.finish();
                const draft: proposals.Draft = .{ .old = old orelse return error.BadPayload, .new = new orelse return error.BadPayload };
                if (draft.old.len == 0) empty_old = true;
                if (drafts.items.len < proposals.max_edits) drafts.appendAssumeCapacity(draft);
            }
            have_edits = true;
        } else if (std.mem.eql(u8, k, "summary")) {
            summary = try p.str();
        } else try p.skipValue();
    }
    try p.finish();
    if (!have_edits) return error.BadPayload;
    const want = buffer orelse return error.BadPayload;

    const buffer_number = std.math.cast(u32, want) orelse return .{ .failed = "no_such_buffer" };
    const bid: editor.BufferId = @fromBackingInt(buffer_number);
    const info = (try infoOf(rt, gpa, bid)) orelse return .{ .failed = "no_such_buffer" };
    if (!hub.shared(rt, info.path)) return .{ .failed = "no_such_buffer" }; // not shared: as for a buffer that is not open

    if (empty_old) return .{ .failed = "empty" };
    if (too_big) return .{ .failed = "too_big" }; // more than `max_edits`: `add` would say the same
    const n = proposals.add(hub, rt, me, buffer_number, drafts.items, summary) catch |e| switch (e) {
        error.NoSuchBuffer => return .{ .failed = "no_such_buffer" },
        error.Empty => return .{ .failed = "empty" },
        error.NotFound => return .{ .failed = "not_found" },
        error.Ambiguous => return .{ .failed = "ambiguous" },
        error.Overlap => return .{ .failed = "overlap" },
        error.TooBig => return .{ .failed = "too_big" },
        error.TooMany => return .{ .failed = "too_many" },
        error.OutOfMemory => return error.OutOfMemory,
    };

    try out.map(3);
    try out.str("proposal");
    try out.uint(n);
    try out.str("state");
    try out.str("pending");
    try out.str("edits");
    try out.uint(drafts.items.len);
    return .ok;
}

pub fn proposalsOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    try proposals.sync(hub, rt);
    const me = peer.session orelse return .no_session;

    var p = try payload.Payload.init(bytes);
    var want: ?proposals.State = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "state")) {
            want = std.meta.stringToEnum(proposals.State, try p.str()) orelse return error.BadPayload;
        } else try p.skipValue();
    }
    try p.finish();

    var n: usize = 0;
    for (hub.proposals.items.items) |pr| {
        if (pr.session != me) continue;
        if (want) |w| {
            if (pr.state != w) continue;
        }
        n += 1;
    }

    try out.map(1);
    try out.str("proposals");
    try out.array(n);
    for (hub.proposals.items.items) |pr| {
        if (pr.session != me) continue;
        if (want) |w| {
            if (pr.state != w) continue;
        }
        try out.map(6);
        try out.str("proposal");
        try out.uint(pr.id);
        try out.str("buffer");
        try out.uint(pr.buffer);
        try out.str("state");
        try out.str(@tagName(pr.state));
        try out.str("summary");
        _ = try payload.writeLossy(gpa, out, pr.summary);
        try out.str("edits");
        try out.uint(pr.edits.len);
        try out.str("created");
        try out.int(pr.created_ms);
    }
    return .ok;
}

pub fn withdrawOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    _ = gpa;
    try proposals.sync(hub, rt);
    const me = peer.session orelse return .no_session;

    var p = try payload.Payload.init(bytes);
    var id: ?u64 = null;
    while (try p.key()) |k| {
        if (std.mem.eql(u8, k, "proposal")) id = try p.uint() else try p.skipValue();
    }
    try p.finish();
    const want = id orelse return error.BadPayload;
    const number = std.math.cast(u32, want) orelse return .{ .failed = "not_found" };

    proposals.withdraw(hub, rt, me, number) catch |e| switch (e) {
        error.NotFound => return .{ .failed = "not_found" },
        error.NotPending => return .{ .failed = "not_pending" },
        error.OutOfMemory => return error.OutOfMemory,
    };
    try out.map(0);
    return .ok;
}
