//! The core level of `fugon --embed`: what a client that draws the editor itself needs, as `ext` ops of the protocol on the same connection and the
//! same editor as the host level (so a client can mix them: a core `insert`, then a `view`, shows the typing). Every op has a MessagePack map as its
//! payload and answers with a map; a payload that is not the map an op reads is `error.BadPayload` (the service answers `bad_request`), a key an op
//! does not know is skipped (a later version may add one), and an op that is not here is not known (`answer` says so with `false`).
//!
//! | op | payload | answer |
//! | --- | --- | --- |
//! | `actions` | `{}` | `{actions: [{id, label, group, available}]}`: the catalog (`editor.actions`), `group` the group's name, `available` for the caret now |
//! | `run` | `{action: id}` | `{ran: bool}`: runs the catalog action with the shared host code (`keymap.Ui.runBinding`), as the palette does; `ran` is false when it was not available. An unknown id is `BadPayload` |
//! | `insert` | `{text}` | `{}`: typed text at every caret (`Command.insert`) |
//! | `move` | `{to: offset}` | `{}`: one caret at the byte offset (clamped to the text) |
//! | `select` | `{anchor, head}` | `{}`: one selection (offsets clamped to the text) |
//! | `text` | `{}` | `{text, path: str or nil, dirty, selections: [[anchor, head]...], primary: index}`: the current buffer |
//! | `snapshot` | `{rows: n (24), top: line (0)}` | `{total_lines, line, col, rows: [{line, text, marks: [[start, end, kind]...]}]}`: what a host paints from: the visible lines from `top`, the decorations of each line (bytes from the line's start, `kind` the name of the decoration's kind) |
//!
//! No op blocks and none writes more than the limits below allow.
const std = @import("std");
const protocol = @import("protocol");
const editor = @import("editor");
const keymap = @import("keymap");

const mp = protocol.msgpack;

pub const Error = error{BadPayload} || std.mem.Allocator.Error || mp.WriteError;

/// The most rows one `snapshot` answers: a host asks again for more, and the answer stays far under the protocol's frame limit.
pub const max_snapshot_rows: usize = 1000;

/// Runs the op `op` with `payload` and writes its answer (one MessagePack map) into `out`. False, with nothing written, when there is no such op.
pub fn answer(
    gpa: std.mem.Allocator,
    rt: *editor.Runtime,
    ui: *keymap.Ui,
    op: []const u8,
    payload: []const u8,
    out: *mp.Writer,
) Error!bool {
    _ = .{ gpa, rt, ui, op, payload, out };
    @panic("TODO");
}
