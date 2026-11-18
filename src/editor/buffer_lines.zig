const std = @import("std");
const core = @import("root.zig");

pub fn LinesOf(comptime Self: type) type {
    return struct {
        const Store = @FieldType(Self, "store");

        /// `.delete_word_back` and `.delete_word_forward`: for each caret that selects nothing, deletes between it and `words.wordLeft` or
        /// `words.wordRight` of it (one undo step for all of them, carets that touch merge like in `deleteEverywhere`); a selection is deleted as
        /// it is.
        pub fn deleteWord(ed: *Self, forward: bool) !void {
            const gpa = ed.store.gpa;
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(gpa);
            for (ed.sels.items) |s| {
                var e: core.Edit = .{ .start = s.start(), .end = s.end(), .text = "" };
                if (s.isEmpty()) {
                    if (forward) {
                        if (s.head >= ed.store.len()) continue;
                        e.end = core.words.wordRight(&ed.store, s.head);
                    } else {
                        if (s.head == 0) continue;
                        e.start = core.words.wordLeft(&ed.store, s.head);
                    }
                    if (e.start == e.end) continue; // nothing between the caret and the end of the text
                }
                // carets next to each other can ask for overlapping or touching ranges: one deletion over the union
                if (edits.items.len > 0 and e.start <= edits.items[edits.items.len - 1].end) {
                    const last = &edits.items[edits.items.len - 1];
                    last.end = @max(last.end, e.end);
                    continue;
                }
                try edits.append(gpa, e);
            }
            try ed.transact(edits.items, .cursor_after);
        }

        // ---- lines ----

        /// `.newline`: breaks the line at every caret like inserting "\n", and puts on the new line the indentation of the line the caret was on
        /// (its leading spaces and tabs, no more than the caret's column), plus one level (`tab_width` spaces) when the byte before the caret is `{`,
        /// `(` or `[`; when the byte after it is the matching closer, the closer goes on a line of its own after that, at the original indentation
        /// (`{|}` becomes `{`, an indented empty line with the caret on it, `}`). A selection is replaced as in the plain insert.
        pub fn newlineEverywhere(ed: *Self) !void {
            return ed.newlineWith(null);
        }

        /// `.insert` of `typed` at every selection, with the runtime's say about a line that is only blanks before the caret (typing a closing bracket:
        /// the electric closer). `dedents`, when given, has one entry per selection (in order); an entry that is not null, for a selection that
        /// selects nothing and has only spaces and tabs between its line's start and the caret, replaces those blanks and the selection by `base`
        /// followed by `typed`, with the caret after `typed`. Every other selection is the plain insert. One `transact`, so one undo step.
        /// `null`, or a `dedents` of another length, is the plain insert.
        pub fn insertWith(ed: *Self, typed: []const u8, dedents: ?[]const ?[]const u8) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            const n = ed.sels.items.len;
            const primary = ed.primary;
            const edits = try a.alloc(core.Edit, n);
            const carets = try a.alloc(usize, n);
            const use_dedents = dedents != null and dedents.?.len == n;
            var delta: isize = 0;
            var prev_end: usize = 0;
            for (ed.sels.items, 0..) |s, i| {
                const caret = s.start();
                var start = s.start();
                var end = s.end();
                var ins: []const u8 = typed;
                if (use_dedents) {
                    const dedent: ?[]const u8 = dedents.?[i];
                    if (dedent != null and s.isEmpty()) {
                        const line = b.lineOf(start);
                        const ls = b.lineStart(line);
                        const lt = b.line(line);
                        const off = start - ls;
                        var k: usize = 0;
                        while (k < off and (lt[k] == ' ' or lt[k] == '\t')) k += 1;
                        if (k == off) { // only blanks between the line's start and the caret
                            ins = try std.fmt.allocPrint(a, "{s}{s}", .{ dedent.?, typed });
                            start = ls;
                            end = caret;
                        }
                    }
                }
                // edits must stay ordered and not overlap: a blank line shared by two carets can make one dedent reach back into another
                if (start < prev_end) {
                    start = caret;
                    end = caret;
                    ins = typed;
                }
                const at = @as(usize, @intCast(@as(isize, @intCast(start)) + delta));
                carets[i] = at + ins.len;
                edits[i] = .{ .start = start, .end = end, .text = ins };
                delta += @as(isize, @intCast(ins.len)) - @as(isize, @intCast(end - start));
                // a later edit must start past this one: past what it removed, and past the point where it inserted
                prev_end = if (start == end) start + 1 else end;
            }
            try ed.transact(edits, .keep);
            const sels = try a.alloc(core.Selection, n);
            for (carets, sels) |caret, *out| out.* = .{ .anchor = caret, .head = caret, .goal_col = ed.cellAt(caret) };
            ed.setSelectionsAfter(sels, primary);
        }

        /// `.insert` of `typed` (one byte, as typed) at every selection, with the runtime's say per selection in `acts` (one entry per selection, in
        /// order; `null`, or a list of another length, is `.plain` everywhere):
        /// - `.plain`: the plain insert (a selection is replaced);
        /// - `.dedent(base)`: as an entry of `insertWith`;
        /// - `.pair(closer)`: for a selection that selects nothing, inserts `typed` and `closer` and puts the caret between them; for a selection
        ///   that selects something, the plain insert;
        /// - `.step`: for a selection that selects nothing and has a byte after it, inserts nothing and moves the caret past that byte (the typed
        ///   closer or quote is taken by the one already there); otherwise the plain insert.
        /// - `.wrap(closer)`: for a selection that selects something, inserts `typed` at its start and `closer` at its end and keeps the selection on
        ///   the same text (anchor and head each one byte later, so the direction is kept); for an empty one, the plain insert.
        /// One `transact`, so one undo step (a list of only steps changes no text: the carets move and nothing goes on the undo stack).
        /// A selection is an empty caret afterwards, except one that was wrapped.
        pub fn typeWith(ed: *Self, typed: []const u8, acts: ?[]const core.TypedAction) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            const n = ed.sels.items.len;
            const primary = ed.primary;
            const use_acts = acts != null and acts.?.len == n;
            // at most two edits per selection: the two halves of a wrap
            const edits = try a.alloc(core.Edit, 2 * n);
            const sels = try a.alloc(core.Selection, n);
            var count: usize = 0;
            var delta: isize = 0;
            var prev_end: usize = 0;
            for (ed.sels.items, 0..) |s, i| {
                const start = s.start();
                const end = s.end();
                const act: core.TypedAction = if (use_acts) acts.?[i] else .plain;
                var local: [2]core.Edit = undefined;
                var local_n: usize = 0;
                var anchor: usize = undefined;
                var head: usize = undefined;
                switch (act) {
                    .plain => {
                        local[0] = .{ .start = start, .end = end, .text = typed };
                        local_n = 1;
                        anchor = start + typed.len;
                        head = anchor;
                    },
                    .dedent => |base| {
                        var e_start = start;
                        var e_end = end;
                        var ins = typed;
                        if (s.isEmpty()) {
                            const line = b.lineOf(start);
                            const ls = b.lineStart(line);
                            const lt = b.line(line);
                            const off = start - ls;
                            var k: usize = 0;
                            while (k < off and (lt[k] == ' ' or lt[k] == '\t')) k += 1;
                            if (k == off) { // only blanks between the line's start and the caret
                                e_start = ls;
                                e_end = start;
                                ins = try std.fmt.allocPrint(a, "{s}{s}", .{ base, typed });
                            }
                        }
                        local[0] = .{ .start = e_start, .end = e_end, .text = ins };
                        local_n = 1;
                        anchor = e_start + ins.len;
                        head = anchor;
                    },
                    .pair => |closer| {
                        if (s.isEmpty()) {
                            const ins = try a.alloc(u8, typed.len + 1);
                            @memcpy(ins[0..typed.len], typed);
                            ins[typed.len] = closer;
                            local[0] = .{ .start = start, .end = end, .text = ins };
                            anchor = start + typed.len;
                            head = anchor;
                        } else {
                            local[0] = .{ .start = start, .end = end, .text = typed };
                            anchor = start + typed.len;
                            head = anchor;
                        }
                        local_n = 1;
                    },
                    .step => {
                        if (s.isEmpty() and start < b.len()) {
                            anchor = b.next(start);
                            head = anchor;
                        } else {
                            local[0] = .{ .start = start, .end = end, .text = typed };
                            local_n = 1;
                            anchor = start + typed.len;
                            head = anchor;
                        }
                    },
                    .wrap => |closer| {
                        if (!s.isEmpty()) {
                            const closing = try a.alloc(u8, 1);
                            closing[0] = closer;
                            local[0] = .{ .start = start, .end = start, .text = typed };
                            local[1] = .{ .start = end, .end = end, .text = closing };
                            local_n = 2;
                            anchor = s.anchor + typed.len;
                            head = s.head + typed.len;
                        } else {
                            local[0] = .{ .start = start, .end = end, .text = typed };
                            local_n = 1;
                            anchor = start + typed.len;
                            head = anchor;
                        }
                    },
                }
                // edits must stay ordered and not overlap: a blank line shared by two carets can make one dedent reach back into another
                if (local_n > 0 and local[0].start < prev_end) {
                    local[0] = .{ .start = start, .end = end, .text = typed };
                    local_n = 1;
                    anchor = start + typed.len;
                    head = anchor;
                }
                sels[i] = .{
                    .anchor = shift(anchor, delta),
                    .head = shift(head, delta),
                };
                for (local[0..local_n]) |e| {
                    edits[count] = e;
                    count += 1;
                    delta += @as(isize, @intCast(e.text.len)) - @as(isize, @intCast(e.end - e.start));
                }
                if (local_n > 0) {
                    const last = local[local_n - 1];
                    // a later edit must start past this one: past what it removed, and past the point where it inserted
                    prev_end = if (last.start == last.end) last.start + 1 else last.end;
                }
            }
            if (count == 0) {
                // only steps: the carets move and nothing goes on the undo stack
                try ed.setSelections(sels, primary);
                return;
            }
            try ed.transact(edits[0..count], .keep);
            for (sels) |*s| s.goal_col = ed.cellAt(s.head);
            ed.setSelectionsAfter(sels, primary);
        }

        /// `at` moved through `delta` bytes (the running change of the edits taken so far).
        fn shift(at: usize, delta: isize) usize {
            return @intCast(@as(isize, @intCast(at)) + delta);
        }

        /// `.delete_back` where `pairs`, when given (one entry per selection, in order), says that the selection is an empty caret between the two
        /// halves of an auto-closed pair: for those the byte before the caret and the byte after it are both deleted (one byte each: the halves are
        /// ASCII). Every other selection is `deleteEverywhere(false)`. One undo step. `null`, or a list of another length, is `deleteEverywhere(false)`.
        pub fn deleteBackWith(ed: *Self, pairs: ?[]const bool) !void {
            const gpa = ed.store.gpa;
            const use_pairs = pairs != null and pairs.?.len == ed.sels.items.len;
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(gpa);
            for (ed.sels.items, 0..) |s, i| {
                var e: core.Edit = .{ .start = s.start(), .end = s.end(), .text = "" };
                if (s.isEmpty()) {
                    // between the two halves of an empty pair: both go (one byte each)
                    if (use_pairs and pairs.?[i] and s.head > 0 and s.head < ed.store.len()) {
                        e.start = s.head - 1;
                        e.end = s.head + 1;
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

        /// `newlineEverywhere` with the runtime's say about the indentation: `hints`, when given, has one entry per selection (in order), and each
        /// replaces the text rule for that selection:
        /// - `.keep`: the line's own indentation as far as the caret, and no extra level after a bracket;
        /// - `.top`: no indentation;
        /// - `.inside(base)`: `base` plus one level; but when the next byte after the caret is a closing `)`, `]` or `}` the new line gets `base` alone,
        ///   and when that closer is right there with its opener right before the caret (`{|}`), the three-line form of the text rule is used with `base`
        ///   as the closer's indentation.
        /// `null`, or a `hints` of another length, is the plain text rule.
        pub fn newlineWith(ed: *Self, hints: ?[]const core.IndentHint) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            const n = ed.sels.items.len;
            const primary = ed.primary;
            const edits = try a.alloc(core.Edit, n);
            const carets = try a.alloc(usize, n);
            const use_hints = hints != null and hints.?.len == n;
            var delta: isize = 0;
            for (ed.sels.items, 0..) |s, i| {
                const start = s.start();
                const end = s.end();
                const line = b.lineOf(start);
                const ls = b.lineStart(line);
                const lt = b.line(line);
                var ws: usize = 0;
                while (ws < lt.len and (lt[ws] == ' ' or lt[ws] == '\t')) ws += 1;
                var ins: []const u8 = undefined;
                var rel: usize = undefined;
                if (use_hints) {
                    switch (hints.?[i]) {
                        .keep => {
                            const indent = lt[0..@min(ws, start - ls)];
                            ins = try std.fmt.allocPrint(a, "\n{s}", .{indent});
                            rel = ins.len;
                        },
                        .top => {
                            ins = "\n";
                            rel = ins.len;
                        },
                        .inside => |base| {
                            const closer: ?u8 = if (end < b.len()) b.byteAt(end) else null;
                            const next_is_closer = closer != null and switch (closer.?) {
                                ')', ']', '}' => true,
                                else => false,
                            };
                            if (!next_is_closer) {
                                const indent = try std.fmt.allocPrint(a, "{s}    ", .{base});
                                ins = try std.fmt.allocPrint(a, "\n{s}", .{indent});
                                rel = ins.len;
                            } else if (start == end and start > 0 and b.byteAt(start - 1) == switch (closer.?) {
                                ')' => @as(u8, '('),
                                ']' => @as(u8, '['),
                                '}' => @as(u8, '{'),
                                else => unreachable,
                            }) {
                                // `{|}`: the text rule's three-line form, with `base` as the closer's indentation
                                const inner = try std.fmt.allocPrint(a, "{s}    ", .{base});
                                ins = try std.fmt.allocPrint(a, "\n{s}\n{s}", .{ inner, base });
                                rel = 1 + inner.len;
                            } else {
                                ins = try std.fmt.allocPrint(a, "\n{s}", .{base});
                                rel = ins.len;
                            }
                        },
                    }
                } else {
                    var indent: []const u8 = lt[0..@min(ws, start - ls)];
                    const open: ?u8 = if (start > 0) switch (b.byteAt(start - 1)) {
                        '{', '(', '[' => b.byteAt(start - 1),
                        else => null,
                    } else null;
                    const pair = open != null and start == end and end < b.len() and switch (open.?) {
                        '{' => b.byteAt(end) == '}',
                        '(' => b.byteAt(end) == ')',
                        '[' => b.byteAt(end) == ']',
                        else => false,
                    };
                    if (pair) {
                        const inner = try std.fmt.allocPrint(a, "{s}    ", .{indent});
                        ins = try std.fmt.allocPrint(a, "\n{s}\n{s}", .{ inner, lt[0..ws] });
                        rel = 1 + inner.len;
                    } else {
                        if (open != null) indent = try std.fmt.allocPrint(a, "{s}    ", .{indent});
                        ins = try std.fmt.allocPrint(a, "\n{s}", .{indent});
                        rel = ins.len;
                    }
                }
                const at = @as(usize, @intCast(@as(isize, @intCast(start)) + delta));
                carets[i] = at + rel;
                edits[i] = .{ .start = start, .end = end, .text = ins };
                delta += @as(isize, @intCast(ins.len)) - @as(isize, @intCast(end - start));
            }
            try ed.transact(edits, .keep);
            const sels = try a.alloc(core.Selection, n);
            for (carets, sels) |caret, *out| out.* = .{ .anchor = caret, .head = caret, .goal_col = ed.cellAt(caret) };
            ed.setSelectionsAfter(sels, primary);
        }

        /// `.duplicate_lines`: for the lines each selection touches (a caret's line; selections that share a line count once), inserts a copy of them
        /// after the last of them, and moves the carets and selections onto the copy (same columns). When the last line has no newline at the end, a
        /// newline is put before the copy so the copy is a line of its own.
        pub fn duplicateLines(ed: *Self) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            var blocks: std.ArrayList(LineBlock) = .empty;
            defer blocks.deinit(ed.store.gpa);
            try ed.lineBlocks(false, &blocks);
            if (blocks.items.len == 0) return;

            const n = ed.sels.items.len;
            const primary = ed.primary;
            const edits = try a.alloc(core.Edit, blocks.items.len);
            const bases = try a.alloc(usize, blocks.items.len);
            var delta: usize = 0;
            for (blocks.items, edits, bases) |blk, *e, *base| {
                const ls = b.lineStart(blk.first);
                const content_end = b.lineStart(blk.last) + b.line(blk.last).len;
                const content = try b.copyRange(a, ls, content_end);
                if (content_end < b.len()) {
                    e.* = .{ .start = content_end + 1, .end = content_end + 1, .text = try std.fmt.allocPrint(a, "{s}\n", .{content}) };
                } else {
                    e.* = .{ .start = content_end, .end = content_end, .text = try std.fmt.allocPrint(a, "\n{s}", .{content}) };
                }
                base.* = content_end + 1 + delta;
                delta += e.text.len;
            }
            const sels = try a.alloc(core.Selection, n);
            for (ed.sels.items, 0..) |s, i| {
                const k = blockOf(blocks.items, b.lineOf(s.start()));
                const ls = b.lineStart(blocks.items[k].first);
                const base = bases[k];
                sels[i] = .{ .anchor = s.anchor - ls + base, .head = s.head - ls + base };
            }
            try ed.transact(edits, .keep);
            for (sels) |*s| s.goal_col = ed.cellAt(s.head);
            ed.setSelectionsAfter(sels, primary);
        }

        /// `.delete_lines`: removes the lines the selections touch, newline included; the caret goes to the same column (in cells) of the line that
        /// took the place of the (first) removed one, clamped to its length. When the removed lines include the last of the text, the newline before
        /// them goes instead, and the caret goes to the same column of the new last line, clamped.
        pub fn deleteLines(ed: *Self) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            var blocks: std.ArrayList(LineBlock) = .empty;
            defer blocks.deinit(ed.store.gpa);
            try ed.lineBlocks(false, &blocks);
            if (blocks.items.len == 0) return;

            const n = ed.sels.items.len;
            const primary = ed.primary;
            const last_line = b.lineCount() - 1;
            const targets = try a.alloc(usize, blocks.items.len);
            const cells = try a.alloc(usize, n);
            const lines = try a.alloc(usize, n);
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(ed.store.gpa);
            var removed: usize = 0;
            var prev_end: usize = 0;
            for (blocks.items, 0..) |blk, k| {
                var start: usize = undefined;
                var end: usize = undefined;
                if (blk.last == last_line) {
                    targets[k] = if (blk.first > removed) blk.first - 1 - removed else 0;
                    start = if (blk.first == 0) 0 else b.lineStart(blk.first) - 1;
                    end = b.len();
                } else {
                    targets[k] = blk.first - removed;
                    start = b.lineStart(blk.first);
                    end = b.lineStart(blk.last + 1);
                    removed += blk.last - blk.first + 1;
                }
                if (start < prev_end) start = prev_end; // blocks that touch: the newline between them goes once
                if (end > start) try edits.append(ed.store.gpa, .{ .start = start, .end = end, .text = "" });
                prev_end = end;
            }
            for (ed.sels.items, 0..) |s, i| {
                cells[i] = ed.cellAt(s.start());
                const k = blockOf(blocks.items, b.lineOf(s.start()));
                lines[i] = targets[k];
            }
            if (edits.items.len == 0) return;
            try ed.transact(edits.items, .keep);
            const count = ed.store.lineCount();
            const sels = try a.alloc(core.Selection, n);
            for (cells, lines, sels) |cell, tline, *out| {
                const head = ed.offsetAtCell(@min(tline, count - 1), cell);
                out.* = .{ .anchor = head, .head = head, .goal_col = ed.cellAt(head) };
            }
            ed.setSelectionsAfter(sels, primary);
        }

        /// `.move_lines_up` (`delta` -1) and `.move_lines_down` (1): swaps the block of lines the selections touch with the line above or below it,
        /// the carets and selections going along (same columns). Nothing when the block is already at the edge. For several selections each separate
        /// block moves; blocks that touch merge into one. When the last line has no newline, the swap still leaves the text ending the same way (the
        /// last line stays the one without it).
        pub fn moveLines(ed: *Self, delta: isize) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            var blocks: std.ArrayList(LineBlock) = .empty;
            defer blocks.deinit(ed.store.gpa);
            try ed.lineBlocks(true, &blocks);
            if (blocks.items.len == 0) return;

            const n = ed.sels.items.len;
            const primary = ed.primary;
            const shifts = try a.alloc(isize, blocks.items.len);
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(ed.store.gpa);
            for (blocks.items, 0..) |blk, k| {
                shifts[k] = 0;
                var region_first: usize = undefined;
                var region_last: usize = undefined;
                var neighbour: usize = undefined;
                if (delta < 0) {
                    if (blk.first == 0) continue;
                    neighbour = blk.first - 1;
                    region_first = blk.first - 1;
                    region_last = blk.last;
                } else {
                    if (blk.last + 1 >= b.lineCount()) continue;
                    neighbour = blk.last + 1;
                    region_first = blk.first;
                    region_last = blk.last + 1;
                }
                const nlen = b.line(neighbour).len;
                shifts[k] = if (delta < 0) -@as(isize, @intCast(nlen + 1)) else @intCast(nlen + 1);
                const region_end = b.lineStart(region_last) + b.line(region_last).len;
                const has_nl = region_end < b.len();
                var joined: std.ArrayList(u8) = .empty;
                var first = true;
                if (delta < 0) {
                    for (blk.first..blk.last + 1) |line| {
                        try appendLineText(a, b, &joined, line, first);
                        first = false;
                    }
                    try appendLineText(a, b, &joined, neighbour, first);
                } else {
                    try appendLineText(a, b, &joined, neighbour, first);
                    first = false;
                    for (blk.first..blk.last + 1) |line| {
                        try appendLineText(a, b, &joined, line, first);
                        first = false;
                    }
                }
                if (has_nl) try joined.append(a, '\n');
                try edits.append(ed.store.gpa, .{
                    .start = b.lineStart(region_first),
                    .end = if (has_nl) region_end + 1 else region_end,
                    .text = joined.items,
                });
            }
            if (edits.items.len == 0) return;
            const sels = try a.alloc(core.Selection, n);
            const text_len = b.len(); // moving lines does not change the length
            for (ed.sels.items, 0..) |s, i| {
                const k = blockOf(blocks.items, b.lineOf(s.start()));
                const sh = shifts[k];
                // A selection that ends at the start of the line below the block shifts with the block, but when that line is the last one and has no
                // newline the block's own newline is gone after the move, and the shifted end would be past the text: it ends at the end of the text.
                const anchor = @min(@as(usize, @intCast(@as(isize, @intCast(s.anchor)) + sh)), text_len);
                const head = @min(@as(usize, @intCast(@as(isize, @intCast(s.head)) + sh)), text_len);
                sels[i] = .{ .anchor = anchor, .head = head };
            }
            try ed.transact(edits.items, .keep);
            for (sels) |*s| s.goal_col = ed.cellAt(s.head);
            ed.setSelectionsAfter(sels, primary);
        }

        /// `.indent` and `.outdent` (`out`): for the lines each selection touches (a caret's line; a selection that ends at the very start of a line
        /// does not touch that line), puts `tab_width` spaces at the start, or takes one level off: one leading tab, or up to `tab_width` leading spaces.
        /// The carets and selections keep their text (they shift with the line). Blank lines are left alone when indenting. `.tab` calls `indent` when
        /// any selection spans more than one line, and inserts spaces as before otherwise.
        pub fn indentLines(ed: *Self, out: bool) !void {
            const b = &ed.store;
            const spaces: [core.tab_width]u8 = @splat(' ');
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(ed.store.gpa);
            var next_line: usize = 0;
            for (ed.sels.items) |s| {
                const first = b.lineOf(s.start());
                const last = b.lineOf(lastByte(b, s));
                var line = @max(first, next_line);
                while (line <= last) : (line += 1) {
                    const ls = b.lineStart(line);
                    const lt = b.line(line);
                    if (out) {
                        var n: usize = 0;
                        if (lt.len > 0 and lt[0] == '\t') {
                            n = 1;
                        } else {
                            while (n < lt.len and n < core.tab_width and lt[n] == ' ') n += 1;
                        }
                        if (n > 0) try edits.append(ed.store.gpa, .{ .start = ls, .end = ls + n, .text = "" });
                    } else {
                        if (std.mem.trim(u8, lt, " \t").len == 0) continue;
                        try edits.append(ed.store.gpa, .{ .start = ls, .end = ls, .text = &spaces });
                    }
                }
                next_line = @max(next_line, last + 1);
            }
            try ed.transact(edits.items, .keep);
        }

        /// `.toggle_comment`: with `comment_prefix` empty nothing. Otherwise, for the lines the selections touch (as in `indentLines`) that are not
        /// blank: when all of them have the prefix as their first non-blank text (with or without one space after it), the prefix and that space are
        /// removed; otherwise the prefix and a space are put in front of the text at the smallest indentation among them (blank lines untouched).
        pub fn toggleComment(ed: *Self) !void {
            if (ed.comment_prefix.len == 0) return;
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const b = &ed.store;
            const Line = struct { line: usize, indent: usize };
            var lines: std.ArrayList(Line) = .empty;
            var next_line: usize = 0;
            for (ed.sels.items) |s| {
                const first = b.lineOf(s.start());
                const last = b.lineOf(lastByte(b, s));
                var line = @max(first, next_line);
                while (line <= last) : (line += 1) {
                    const lt = b.line(line);
                    var indent: usize = 0;
                    while (indent < lt.len and (lt[indent] == ' ' or lt[indent] == '\t')) indent += 1;
                    if (std.mem.trim(u8, lt, " \t").len == 0) continue; // blank
                    try lines.append(a, .{ .line = line, .indent = indent });
                }
                next_line = @max(next_line, last + 1);
            }
            if (lines.items.len == 0) return;

            var all = true;
            for (lines.items) |ln| {
                const lt = b.line(ln.line);
                if (!std.mem.startsWith(u8, lt[ln.indent..], ed.comment_prefix)) {
                    all = false;
                    break;
                }
            }
            var edits: std.ArrayList(core.Edit) = .empty;
            defer edits.deinit(ed.store.gpa);
            if (all) {
                for (lines.items) |ln| {
                    const ls = b.lineStart(ln.line);
                    const lt = b.line(ln.line);
                    const at = ls + ln.indent;
                    const end = at + ed.comment_prefix.len;
                    const space: usize = if (end < ls + lt.len and lt[end - ls] == ' ') 1 else 0;
                    try edits.append(ed.store.gpa, .{ .start = at, .end = end + space, .text = "" });
                }
            } else {
                var min_indent: usize = std.math.maxInt(usize);
                for (lines.items) |ln| min_indent = @min(min_indent, ln.indent);
                const pre = try std.fmt.allocPrint(a, "{s} ", .{ed.comment_prefix});
                for (lines.items) |ln| {
                    const at = b.lineStart(ln.line) + min_indent;
                    try edits.append(ed.store.gpa, .{ .start = at, .end = at, .text = pre });
                }
            }
            try ed.transact(edits.items, .keep);
        }

        const LineBlock = struct { first: usize, last: usize };

        /// The blocks of lines the selections touch (see `lastByte`), in order. Overlapping blocks are merged; `join_adjacent` also
        /// merges ones that only touch (as `moveLines` does).
        pub fn lineBlocks(ed: *const Self, join_adjacent: bool, out: *std.ArrayList(LineBlock)) !void {
            for (ed.sels.items) |s| {
                const first = ed.store.lineOf(s.start());
                const last = ed.store.lineOf(lastByte(&ed.store, s));
                if (out.items.len > 0) {
                    const prev = &out.items[out.items.len - 1];
                    const join = if (join_adjacent) first <= prev.last + 1 else first <= prev.last;
                    if (join) {
                        prev.last = @max(prev.last, last);
                        continue;
                    }
                }
                try out.append(ed.store.gpa, .{ .first = first, .last = last });
            }
        }

        /// Which of `blocks` holds `line` (selections and blocks are both in text order).
        pub fn blockOf(blocks: []const LineBlock, line: usize) usize {
            for (blocks, 0..) |blk, i| {
                if (line >= blk.first and line <= blk.last) return i;
            }
            return blocks.len - 1;
        }

        /// Appends the text of `line` (no newline) to `out`, with a newline first when it is not the first line written.
        pub fn appendLineText(a: std.mem.Allocator, b: *const Store, out: *std.ArrayList(u8), line: usize, first: bool) !void {
            if (!first) try out.append(a, '\n');
            const ls = b.lineStart(line);
            const le = ls + b.line(line).len;
            var parts = b.chunks(ls, le);
            while (parts.next()) |part| try out.appendSlice(a, part);
        }

        /// Puts the selections where an edit that moved them (duplicate, delete, move, newline) has to, recording them for redo too.
        pub fn setSelectionsAfter(ed: *Self, sels: []const core.Selection, primary: usize) void {
            ed.sels.clearRetainingCapacity();
            ed.sels.appendSliceAssumeCapacity(sels);
            ed.primary = @min(primary, ed.sels.items.len - 1);
            ed.normalize();
            const t = &ed.undo_stack.items[ed.undo_stack.items.len - 1];
            const n = @min(ed.sels.items.len, t.after.len);
            @memcpy(t.after[0..n], ed.sels.items[0..n]);
            t.after_len = n;
            t.primary_after = ed.primary;
        }

        pub fn changeCase(ed: *Self, kind: core.CaseKind) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var edits: std.ArrayList(core.Edit) = .empty;
            for (ed.sels.items) |s| {
                if (s.isEmpty()) continue;
                const src = try ed.store.copyRange(a, s.start(), s.end());
                const out = try a.alloc(u8, src.len);
                var word_start = true;
                for (src, out) |c, *o| {
                    o.* = switch (kind) {
                        .upper => std.ascii.toUpper(c),
                        .lower => std.ascii.toLower(c),
                        .title => if (word_start) std.ascii.toUpper(c) else std.ascii.toLower(c),
                    };
                    word_start = !std.ascii.isAlphanumeric(c);
                }
                if (!std.mem.eql(u8, src, out)) try edits.append(a, .{ .start = s.start(), .end = s.end(), .text = out });
            }
            try ed.transact(edits.items, .keep);
        }

        pub fn insertSequence(ed: *Self, q: core.Sequence) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const edits = try a.alloc(core.Edit, ed.sels.items.len);
            for (ed.sels.items, edits, 0..) |s, *e, i| {
                const value = q.start + q.step * @as(i64, @intCast(i));
                e.* = .{ .start = s.start(), .end = s.end(), .text = try core.sequenceText(a, q.kind, value) };
            }
            try ed.transact(edits, .cursor_after);
        }

        pub fn trimTrailing(ed: *Self) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var edits: std.ArrayList(core.Edit) = .empty;
            var next_line: usize = 0; // the first line not yet looked at: two carets on a line trim it once
            for (ed.sels.items) |s| {
                const first = ed.store.lineOf(s.start());
                var line = @max(first, next_line);
                const last = ed.store.lineOf(lastByte(&ed.store, s));
                while (line <= last) : (line += 1) {
                    const ls = ed.store.lineStart(line);
                    const text_line = ed.store.line(line);
                    const kept = std.mem.trimEnd(u8, text_line, " \t");
                    if (kept.len != text_line.len) {
                        try edits.append(a, .{ .start = ls + kept.len, .end = ls + text_line.len, .text = "" });
                    }
                }
                next_line = last + 1;
            }
            try ed.transact(edits.items, .keep);
        }

        pub fn sortLines(ed: *Self, opts: core.SortOptions) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var edits: std.ArrayList(core.Edit) = .empty;
            var next_line: usize = 0;
            for (ed.sels.items) |s| {
                const first = ed.store.lineOf(s.start());
                const last = ed.store.lineOf(lastByte(&ed.store, s));
                if (last == first or first < next_line) continue; // within one line there is nothing to sort
                const lines = try a.alloc([]const u8, last - first + 1);
                for (lines, first..) |*l, n| l.* = try a.dupe(u8, ed.store.line(n)); // copied: `line` lends one at a time
                std.mem.sort([]const u8, lines, opts.descending, lineLess);
                var joined: std.ArrayList(u8) = .empty;
                for (lines, 0..) |l, i| {
                    if (i > 0) try joined.append(a, '\n');
                    try joined.appendSlice(a, l);
                }
                const start = ed.store.lineStart(first);
                const end = ed.store.lineStart(last) + ed.store.line(last).len;
                try edits.append(a, .{ .start = start, .end = end, .text = joined.items });
                next_line = last + 1;
            }
            try ed.transact(edits.items, .keep);
        }

        pub fn lineLess(descending: bool, x: []const u8, y: []const u8) bool {
            return if (descending) std.mem.lessThan(u8, y, x) else std.mem.lessThan(u8, x, y);
        }

        /// The last byte a selection covers: one that ends at the start of a line does not touch that line.
        pub fn lastByte(b: *const Store, s: core.Selection) usize {
            const e = s.end();
            return if (e > s.start() and b.byteAt(e - 1) == '\n') e - 1 else e;
        }
    };
}
