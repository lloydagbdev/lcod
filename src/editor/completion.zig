//! The list of completions the editor shows near the caret, as plain state: what was offered, which of it matches what has been typed
//! since, in what order, and which one is selected. Pure and standalone: it knows nothing of language servers (the runtime fills it
//! in) and nothing of the buffer (the buffer tells it what has been typed). `completion_test.zig` is the specification.
const std = @import("std");

/// One completion, owned by the `State` that holds it.
pub const Item = struct {
    label: []u8,
    /// The language server protocol's `CompletionItemKind` number, 0 when unknown.
    kind: u8,
    detail: []u8,
    /// What typing narrows the list by.
    filter_text: []u8,
    /// The text that goes in.
    new_text: []u8,
    /// Whether the server named the range the text replaces; `start` and `end` are byte offsets in the buffer's text, and mean nothing
    /// when this is false (then the text replaces the word being completed: from the anchor to the caret).
    has_range: bool,
    start: usize,
    end: usize,
};

/// A completion as it is handed in: the same fields, borrowed (`State.set` copies them).
pub const Offer = struct {
    label: []const u8,
    kind: u8 = 0,
    detail: []const u8 = "",
    filter_text: []const u8,
    new_text: []const u8,
    has_range: bool = false,
    start: usize = 0,
    end: usize = 0,
};

/// A byte that can be part of the word being completed: a letter, a digit, an underscore, or part of a multi-byte character.
pub fn isWordByte(c: u8) bool {
    _ = c;
    @panic("TODO");
}

/// How well `filter_text` matches what has been typed, `prefix`: 0 when it starts with it exactly, 1 when it starts with it ignoring
/// ASCII case, 2 when its characters contain the prefix's in order (a subsequence, ignoring ASCII case), null when it does not match.
/// An empty prefix matches everything, with rank 0.
pub fn matchRank(prefix: []const u8, filter_text: []const u8) ?u8 {
    _ = .{ prefix, filter_text };
    @panic("TODO");
}

pub const State = struct {
    gpa: std.mem.Allocator,
    /// Everything that was offered, in the order the server sent it (already sorted by the server's own ranking).
    items: std.ArrayList(Item) = .empty,
    /// The byte offset in the buffer where the word being completed starts.
    anchor: usize = 0,
    /// The server said the list is partial: typing more should ask again.
    is_incomplete: bool = false,
    /// The indexes into `items` of those that match what has been typed, best match first (see `matchRank`), ties in the order offered.
    shown: std.ArrayList(u32) = .empty,
    /// Which of `shown` is selected.
    selected: usize = 0,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{ .gpa = gpa };
    }

    pub fn deinit(s: *State) void {
        s.clear();
        s.items.deinit(s.gpa);
        s.shown.deinit(s.gpa);
    }

    /// Forgets everything.
    pub fn clear(s: *State) void {
        for (s.items.items) |it| {
            s.gpa.free(it.label);
            s.gpa.free(it.detail);
            s.gpa.free(it.filter_text);
            s.gpa.free(it.new_text);
        }
        s.items.clearRetainingCapacity();
        s.shown.clearRetainingCapacity();
        s.selected = 0;
        s.anchor = 0;
        s.is_incomplete = false;
    }

    /// Replaces what is offered with copies of `offers`. Everything is shown (nothing has been typed yet), the first one selected. If
    /// it runs out of memory nothing has changed.
    pub fn set(s: *State, anchor: usize, is_incomplete: bool, offers: []const Offer) !void {
        _ = .{ s, anchor, is_incomplete, offers };
        @panic("TODO");
    }

    /// Recomputes `shown` for what has been typed since the anchor. The selection stays on the same item if it is still shown, else
    /// goes to the first. If it runs out of memory nothing has changed.
    pub fn refilter(s: *State, prefix: []const u8) !void {
        _ = .{ s, prefix };
        @panic("TODO");
    }

    /// How many are shown.
    pub fn count(s: *const State) usize {
        return s.shown.items.len;
    }

    /// The selected item, if any is shown.
    pub fn selectedItem(s: *const State) ?*const Item {
        _ = s;
        @panic("TODO");
    }

    /// Moves the selection by `delta` rows, wrapping around at both ends. Nothing happens when nothing is shown.
    pub fn move(s: *State, delta: isize) void {
        _ = .{ s, delta };
        @panic("TODO");
    }

    /// The first shown row to draw, for a list that has room for `rows` rows: the selected one is always inside, and the window moves
    /// only as far as it must (so scrolling down one row at a time moves the list down one row at a time, and going back up does not
    /// move it until the selection leaves the top). `previous_start` is the start the last drawing used.
    pub fn windowStart(s: *const State, rows: usize, previous_start: usize) usize {
        _ = .{ s, rows, previous_start };
        @panic("TODO");
    }
};

test {
    _ = @import("completion_test.zig");
}
