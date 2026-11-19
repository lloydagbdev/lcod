const std = @import("std");
const core = @import("root.zig");

pub fn SearchOf(comptime Self: type) type {
    return struct {
        /// Where the search stands: whether there is one, how many matches, which is current.
        pub fn searchStatus(ed: *const Self) core.SearchStatus {
            const st = ed.search orelse return .{};
            return .{
                .active = true,
                .count = st.matches.items.len,
                .index = if (st.current) |c| c + 1 else 0,
                .truncated = st.truncated,
                .invalid = st.invalid,
            };
        }

        /// The spec the find state stands for.
        fn specOf(st: *const core.SearchState) core.SearchSpec {
            return .{ .query = st.query, .case = st.case, .whole_word = st.whole_word, .regex = st.regex };
        }

        /// Finds the matches of `st` again in the text as it is now.
        pub fn findInto(ed: *Self, st: *core.SearchState) !void {
            const gpa = ed.store.gpa;
            const hay = try ed.store.toOwned(gpa);
            defer gpa.free(hay);
            st.matches.clearRetainingCapacity();
            const found = try core.search.findAllChecked(gpa, hay, specOf(st), &st.matches);
            st.truncated = found.truncated;
            st.invalid = st.regex and !found.valid;
            st.for_version = ed.text_version;
        }

        /// The first match that starts at or after `pos`, else the first one, else none.
        pub fn matchFrom(st: *const core.SearchState, pos: usize) ?usize {
            for (st.matches.items, 0..) |m, i| {
                if (m.start >= pos) return i;
            }
            return if (st.matches.items.len > 0) 0 else null;
        }

        /// Shows the matches as decorations, the current one marked.
        pub fn publishSearch(ed: *Self) !void {
            const st = ed.search orelse return ed.setDecorations(.search, &.{});
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const items = try arena.allocator().alloc(core.Decoration, st.matches.items.len);
            for (st.matches.items, items, 0..) |m, *d, i| {
                d.* = .{ .start = m.start, .end = m.end, .kind = if (st.current == i) .match_current else .match };
            }
            try ed.setDecorations(.search, items);
        }

        pub fn selectCurrentMatch(ed: *Self) void {
            const st = ed.search orelse return;
            const m = st.matches.items[st.current orelse return];
            ed.sels.items[0] = .{ .anchor = m.start, .head = m.end, .goal_col = ed.cellAt(m.end) };
            ed.sels.shrinkRetainingCapacity(1);
            ed.primary = 0;
            ed.selecting = false;
        }

        pub fn startSearch(ed: *Self, spec: core.SearchSpec) !void {
            if (spec.query.len == 0) return ed.clearSearch();
            const gpa = ed.store.gpa;
            var st: core.SearchState = .{
                .query = try gpa.dupe(u8, spec.query),
                .case = spec.case,
                .whole_word = spec.whole_word,
                .regex = spec.regex,
            };
            errdefer st.deinit(gpa);
            try ed.findInto(&st);
            // the first match at or after the start of the selection: typing more of the query keeps the one already there
            st.current = matchFrom(&st, ed.sels.items[ed.primary].start());
            if (ed.search) |*old| old.deinit(gpa);
            ed.search = st;
            try ed.publishSearch();
            ed.selectCurrentMatch();
        }

        pub fn clearSearch(ed: *Self) void {
            if (ed.search) |*st| st.deinit(ed.store.gpa);
            ed.search = null;
            ed.decos.getPtr(.search).clearRetainingCapacity();
            ed.version_counter +%= 1;
        }

        /// Finds the matches again when the text has changed since they were found.
        pub fn refreshSearch(ed: *Self) !void {
            const st = &(ed.search orelse return);
            if (st.for_version == ed.text_version) return;
            try ed.findInto(st);
            st.current = matchFrom(st, ed.sels.items[ed.primary].start());
            try ed.publishSearch();
        }

        /// The next match (or the previous) after the one the selection is on, or from the caret if it is on none; wraps.
        pub fn searchStep(ed: *Self, delta: i2) !void {
            const st = &(ed.search orelse return);
            const n = st.matches.items.len;
            if (n == 0) return;
            const sel = ed.sels.items[ed.primary];
            var on: ?usize = null; // the match the selection is exactly on
            for (st.matches.items, 0..) |m, i| {
                if (m.start == sel.start() and m.end == sel.end()) on = i;
            }
            var next: usize = undefined;
            if (delta > 0) {
                next = if (on) |i| (i + 1) % n else matchFrom(st, sel.end()) orelse 0;
            } else if (on) |i| {
                next = (i + n - 1) % n;
            } else {
                next = n - 1; // the last one that ends before the selection starts, else wrap to the last
                for (st.matches.items, 0..) |m, i| {
                    if (m.end <= sel.start()) next = i;
                }
            }
            st.current = next;
            ed.selectCurrentMatch();
            try ed.publishSearch();
        }

        pub fn replaceCurrent(ed: *Self, with: []const u8) !void {
            const st = ed.search orelse return;
            const m = st.matches.items[st.current orelse return];
            const gpa = ed.store.gpa;
            var replacer = core.search.Replacer.init(gpa, specOf(&st)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return, // nothing matches, so there is nothing to replace
            };
            defer replacer.deinit(gpa);
            const hay = try ed.store.toOwned(gpa);
            defer gpa.free(hay);
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try replacer.expand(gpa, hay, m, with, &text);
            var edit = [1]core.Edit{.{ .start = m.start, .end = m.end, .text = text.items }};
            try ed.transact(&edit, .cursor_after);
            try ed.refreshSearch(); // the text changed: the matches are found again, from the caret, which is after the replacement
            ed.selectCurrentMatch();
        }

        pub fn replaceAll(ed: *Self, with: []const u8) !void {
            const st = ed.search orelse return;
            if (st.matches.items.len == 0) return;
            const gpa = ed.store.gpa;
            var replacer = core.search.Replacer.init(gpa, specOf(&st)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern => return, // nothing matches, so there is nothing to replace
            };
            defer replacer.deinit(gpa);
            const hay = try ed.store.toOwned(gpa);
            defer gpa.free(hay);
            // Every expanded text stays alive until the transaction is done: an arena holds them all, one string per match.
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const edits = try gpa.alloc(core.Edit, st.matches.items.len);
            defer gpa.free(edits);
            for (st.matches.items, edits) |m, *e| {
                var text: std.ArrayList(u8) = .empty;
                try replacer.expand(arena, hay, m, with, &text);
                e.* = .{ .start = m.start, .end = m.end, .text = text.items };
            }
            try ed.transact(edits, .keep);
            try ed.refreshSearch();
        }

        pub fn deleteEverywhere(ed: *Self, forward: bool) !void {
            const gpa = ed.store.gpa;
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(gpa);
            for (ed.sels.items) |s| {
                var e: core.Edit = .{ .start = s.start(), .end = s.end(), .text = "" };
                if (s.isEmpty()) {
                    if (forward) {
                        if (s.head >= ed.store.len()) continue;
                        e.end = ed.store.next(s.head);
                    } else {
                        if (s.head == 0) continue;
                        e.start = ed.store.prev(s.head);
                    }
                }
                // carets next to each other can ask for overlapping ranges: one deletion over the union
                if (edits.items.len > 0 and e.start < edits.items[edits.items.len - 1].end) {
                    const last = &edits.items[edits.items.len - 1];
                    last.end = @max(last.end, e.end);
                    continue;
                }
                try edits.append(gpa, e);
            }
            try ed.transact(edits.items, .cursor_after);
        }
    };
}
