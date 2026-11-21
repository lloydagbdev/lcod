//! Changing a buffer by its id, for a peer that is not the user (a listener's session): `applyEdits`, and the anchors a proposal keeps on the text while it waits
//! (`setAnchors`, `anchors`). The design is `docs/design-listen-write.md`. Each function is aliased in `Runtime`.
//!
//! Nothing here asks the user: the host decides what may reach `applyEdits` (the review of a proposal is host code). What the core guarantees is that a change is
//! applied whole or not at all, as one undo step marked as its author's, with every view's carets mapped through it and none moved to it.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;

pub const EditError = error{
    OutOfMemory,
    /// The buffer id is not open.
    NoSuchBuffer,
    /// The edits are not ascending, overlap, reach past the end of the text, or there are none. Nothing was applied.
    InvalidEdit,
};

/// A range of a buffer's text that follows the text as it is edited (a `.proposal` decoration). `tag` is the caller's: it comes back unchanged.
pub const Anchor = struct { start: usize, end: usize, tag: u32 };

/// Applies `edits` (ascending, not overlapping, each `start <= end <= text length`, at least one; bytes, not characters: nothing assumes valid UTF-8) to buffer `id`
/// as ONE undo step marked as `author`'s (which is not `core.user_author`: the user's own changes go through `run`).
///
/// - All or nothing: on `NoSuchBuffer`, `InvalidEdit` or an out-of-memory in the transaction itself, the text, the carets, the version and the undo stack are
///   as they were. An out-of-memory in the follow-up after it (the parser, the search, the completion) is returned too, but the change is then made.
/// - The carets of every view of the buffer are mapped through the change (`.keep`), none is moved to it, and the current buffer, the focus and the
///   scroll do not change; a buffer that is not the current one is edited where it is.
/// - The text version rises by one; the buffer is dirty; decorations and parked views follow as for any edit; the language server and the parser hear of it as they
///   do after replace-in-files (`Runtime.afterEdit`), and the search matches and the completion are refreshed if this is the current buffer.
/// - `Runtime.run(.undo)` afterwards takes the whole change back in one step, and moves each view's carets through the undo instead of restoring the ones it
///   had (`Buffer.transactBy`).
pub fn applyEdits(rt: *Runtime, id: core.BufferId, edits: []const core.Edit, author: core.Author) EditError!void {
    const ed = rt.ws.bufferOf(id) orelse return error.NoSuchBuffer;
    const total = ed.text().len();
    // Checked before anything changes: a proposal is applied whole or not at all.
    if (edits.len == 0) return error.InvalidEdit;
    var previous_end: usize = 0;
    for (edits, 0..) |e, i| {
        if (e.start > e.end or e.end > total) return error.InvalidEdit;
        if (i > 0 and e.start < previous_end) return error.InvalidEdit;
        previous_end = e.end;
    }
    try ed.transactBy(edits, .keep, author);
    try rt.afterEdit(); // the same follow-up `run` does after a change outside it: comment prefixes, settings and the parser
    if (rt.ws.currentId() == id) {
        // what the current buffer shows follows the text, as after any command (see `Buffer.run`, `Buffer.replay`)
        const shown = rt.ws.bufferOf(id) orelse return;
        try shown.refreshSearch();
        try shown.refreshCompletion();
    }
}

/// Replaces the anchors of buffer `id` with `list` (empty clears them): a `.proposal` decoration each, with `id = tag`. Ranges are clipped to the text and
/// an empty one is dropped, as for any decoration (`Buffer.setDecorations`). Returns `error.NoSuchBuffer` for an id that is not open. Changes no text, caret or
/// undo step; the text version does not move.
pub fn setAnchors(rt: *Runtime, id: core.BufferId, list: []const Anchor) EditError!void {
    const ed = rt.ws.bufferOf(id) orelse return error.NoSuchBuffer;
    const items = try rt.gpa.alloc(core.Decoration, list.len);
    defer rt.gpa.free(items);
    for (list, items) |a, *d| d.* = .{ .start = a.start, .end = a.end, .kind = .proposal, .id = a.tag };
    try ed.setDecorations(.proposal, items); // clips, drops the empty ones and sorts
}

/// The anchors of buffer `id` as the text has moved them, sorted by start. One that an edit made empty, or whose text an edit replaced whole, is gone from the
/// list. One that an edit fell strictly inside is still here, longer or shorter: the caller compares the text under it (`readBytes`) before trusting it. A reload
/// or revert clears them all. The caller frees the slice. Null for an id that is not open.
pub fn anchors(rt: *const Runtime, gpa: std.mem.Allocator, id: core.BufferId) std.mem.Allocator.Error!?[]Anchor {
    const ed = rt.ws.bufferOf(id) orelse return null;
    const list = ed.decos.get(.proposal).items; // sorted by start (`setDecorations`)
    const out = try gpa.alloc(Anchor, list.len);
    for (list, out) |d, *a| a.* = .{ .start = d.start, .end = d.end, .tag = d.id };
    return out;
}

/// Whose change `run(.undo)` would take back in buffer `id`: `core.user_author` for the user's own, a peer's number for one `applyEdits` made, null when there
/// is nothing to undo or the id is not open. For a message like "undid the change a peer proposed".
pub fn undoAuthor(rt: *const Runtime, id: core.BufferId) ?core.Author {
    const ed = rt.ws.bufferOf(id) orelse return null;
    return ed.topUndoAuthor();
}
