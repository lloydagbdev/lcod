const std = @import("std");
const core = @import("root.zig");

pub fn CompletionOf(comptime Self: type) type {
    return struct {
        /// Whether the completion list is open.
        pub fn completionOpen(ed: *const Self) bool {
            return ed.completion_open;
        }

        /// Opens the completion list with what a language server offered. `anchor` is the byte offset where the word being completed
        /// starts; what has been typed since, up to the caret, narrows the list (see `completion.zig`). Replaces any list that was open.
        /// The list is not opened (and one that was open is closed) when it could not be shown: there is more than one caret, the caret is
        /// not on that word (before `anchor`, on another line, or the text between has something that is not a word byte), or nothing
        /// matches. Not being shown is not an error. If it runs out of memory nothing has changed.
        pub fn offerCompletion(ed: *Self, anchor: usize, is_incomplete: bool, offers: []const core.completion.Offer) !void {
            // A list can only stand for one caret on one word.
            if (ed.sels.items.len != 1) return ed.closeCompletion();
            const sel = ed.sels.items[ed.primary];
            if (!sel.isEmpty()) return ed.closeCompletion();
            const caret = sel.head;
            if (caret < anchor) return ed.closeCompletion();
            if (ed.store.lineOf(anchor) != ed.store.lineOf(caret)) return ed.closeCompletion();

            const gpa = ed.store.gpa;
            const prefix = try ed.store.copyRange(gpa, anchor, caret);
            defer gpa.free(prefix);
            for (prefix) |c| {
                if (!core.completion.isWordByte(c)) return ed.closeCompletion();
            }

            // Build the new list aside, so a failure leaves the old one (or no list) untouched.
            var fresh: core.completion.State = .init(gpa);
            errdefer fresh.deinit();
            try fresh.set(anchor, is_incomplete, offers);
            try fresh.refilter(prefix);
            if (fresh.count() == 0) {
                fresh.deinit();
                return ed.closeCompletion();
            }

            // Nothing below can fail.
            ed.completion.deinit();
            ed.completion = fresh;
            ed.completion_open = true;
            ed.completion_seq = ed.changeSeq();
            ed.completion_window = 0;
            ed.version_counter +%= 1;
        }

        /// Checks the open list against the text and the caret as they are now, after a command: it closes when there is more than one
        /// caret, when an edit since it was last checked started before the anchor (the anchor no longer means what it did; the change
        /// log says), when the caret is before the anchor or on another line, or when the text between the anchor and the caret has a byte
        /// that is not a word byte (`completion.isWordByte`); otherwise it narrows to what that text matches, and closes when nothing does.
        pub fn refreshCompletion(ed: *Self) !void {
            if (!ed.completion_open) return;
            if (ed.sels.items.len != 1) return ed.closeCompletion();
            const sel = ed.sels.items[ed.primary];
            if (!sel.isEmpty()) return ed.closeCompletion();
            const anchor = ed.completion.anchor;
            const caret = sel.head;
            const changes = ed.changesSince(ed.completion_seq) orelse return ed.closeCompletion();
            for (changes) |c| {
                if (c.start < anchor) return ed.closeCompletion();
            }
            if (caret < anchor) return ed.closeCompletion();
            if (ed.store.lineOf(anchor) != ed.store.lineOf(caret)) return ed.closeCompletion();

            const gpa = ed.store.gpa;
            const prefix: []const u8 = if (caret > anchor) try ed.store.copyRange(gpa, anchor, caret) else "";
            defer if (prefix.len != 0) gpa.free(prefix);
            for (prefix) |c| {
                if (!core.completion.isWordByte(c)) return ed.closeCompletion();
            }
            ed.completion_seq = ed.changeSeq();
            ed.completion.refilter(prefix) catch {
                ed.closeCompletion();
                return;
            };
            if (ed.completion.count() == 0) ed.closeCompletion();
        }

        pub fn closeCompletion(ed: *Self) void {
            ed.completion_open = false;
            ed.completion.clear();
            ed.completion_window = 0;
        }

        /// Moves the selection of the open list by `delta` rows.
        pub fn completionMove(ed: *Self, delta: isize) void {
            ed.completion.move(delta);
        }

        /// Puts the selected completion in: its text replaces the range the server named (from its start to the end of the range or to the
        /// caret, whichever is later, because more may have been typed since the server answered), or, when it named none, the word
        /// typed so far (from the anchor to the caret). The caret goes after the new text, as one undo step, and the list closes.
        pub fn acceptCompletion(ed: *Self) !void {
            if (!ed.completion_open) return;
            const item = ed.completion.selectedItem() orelse return ed.closeCompletion();
            const caret = ed.sels.items[ed.primary].head;
            const anchor = ed.completion.anchor;
            var start = anchor;
            var end = @max(caret, anchor);
            if (item.has_range and item.start <= caret) {
                start = item.start;
                end = @max(item.end, caret);
            }
            // The edit's text points into the list: `transact` copies it, so close only after it has run.
            var edit = [1]core.Edit{.{ .start = start, .end = end, .text = item.new_text }};
            try ed.transact(&edit, .cursor_after);
            ed.closeCompletion();
        }

        /// What the list looks like now, for a snapshot: the first row to draw out of a window of at most `rows`, the selected row's
        /// index among all that match, how many match, and the line and display cell where the word being completed starts. Null when
        /// the list is not open. Moves the stored window start as little as possible (see `completion.State.windowStart`).
        pub fn completionWindow(ed: *Self, rows: usize) ?struct { start: usize, selected: usize, total: usize, line: usize, cell: usize } {
            if (!ed.completion_open) return null;
            const start = ed.completion.windowStart(rows, ed.completion_window);
            ed.completion_window = start;
            return .{
                .start = start,
                .selected = ed.completion.selected,
                .total = ed.completion.count(),
                .line = ed.store.lineOf(ed.completion.anchor),
                .cell = ed.cellAt(ed.completion.anchor),
            };
        }
    };
}
