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

const mp = payload.mp;
const ops = @import("ops.zig");

pub fn proposeOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    _ = .{ hub, peer, rt, gpa, bytes, out };
    @panic("TODO");
}

pub fn proposalsOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    _ = .{ hub, peer, rt, gpa, bytes, out };
    @panic("TODO");
}

pub fn withdrawOp(hub: *hub_mod.Hub, peer: *hub_mod.Peer, rt: *editor.Runtime, gpa: std.mem.Allocator, bytes: []const u8, out: *mp.Writer) payload.Error!ops.Outcome {
    _ = .{ hub, peer, rt, gpa, bytes, out };
    @panic("TODO");
}
