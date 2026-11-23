const std = @import("std");
const core = @import("root.zig");

const vcs = @import("vcs");

pub fn MarksOf(comptime Self: type) type {
    return struct {
        /// Sets what the gutter shows for each line against the committed text (a copy; one mark per line, `vcs.diff.marks`), replacing what was there. Not
        /// an edit: no undo step, no change of the text's version, but the buffer's `version_counter` rises so a host redraws. Marks do not move with
        /// the text; the runtime sets them again when it has compared the text with the commit (`runtime_vcs.zig`). An empty slice means none.
        pub fn setChangeMarks(ed: *Self, marks: []const vcs.diff.Mark) !void {
            const gpa = ed.store.gpa;
            try ed.change_marks.ensureTotalCapacity(gpa, marks.len);
            ed.change_marks.clearRetainingCapacity();
            ed.change_marks.appendSliceAssumeCapacity(marks);
            // not an edit: the text's version stays, but a host must redraw
            ed.version_counter +%= 1;
        }

        /// The marks last set, one per line (or fewer than the lines: the rest are `none`).
        pub fn changeMarks(ed: *const Self) []const vcs.diff.Mark {
            return ed.change_marks.items;
        }

        /// `.vcs_next_change` (forward) and `.vcs_previous_change`: the primary caret goes to the start of the first line of the next (previous) stretch,
        /// that is, a line whose mark is not `none` and differs from the mark of the line before it (so a run of added lines is one stretch, an added run
        /// right after a modified run is another). Forward from the line of the caret's head (the next stretch that starts after it), backward the
        /// previous one that starts before it; past the last (first) stretch it wraps to the first (last). One caret afterwards (other selections are
        /// dropped, as for a click), no selection, `goal_col` set. With no marks nothing happens.
        pub fn jumpToChange(ed: *Self, forward: bool) void {
            const marks = ed.change_marks.items;
            if (marks.len == 0) return;
            const caret_line = ed.store.lineOf(ed.sels.items[ed.primary].head);
            var first: ?usize = null;
            var last: ?usize = null;
            var found: ?usize = null;
            for (marks, 0..) |mark, line| {
                if (mark == .none) continue;
                // the line a stretch of the same mark starts at
                if (line > 0 and marks[line - 1] == mark) continue;
                if (first == null) first = line;
                last = line;
                if (forward) {
                    if (line > caret_line and found == null) found = line;
                } else if (line < caret_line) {
                    found = line; // the last one before the caret's line
                }
            }
            const target = found orelse (if (forward) first else last) orelse return;
            const at = ed.store.lineStart(target);
            ed.sels.items[0] = .{ .anchor = at, .head = at, .goal_col = ed.cellAt(at) };
            ed.sels.shrinkRetainingCapacity(1);
            ed.primary = 0;
        }

        /// Toggles a breakpoint on the line of the primary caret and says whether there is one now. A line mark that moves with the text (it is
        /// a `debug` decoration covering the first byte of the line, `[line start, line start + 1)`; the newline counts as a byte, so an empty line
        /// can have one). The last line, when it is empty and at the end of the text, has no byte to mark: nothing is set and the answer is false.
        /// The `execution` mark, if there is one, is left as it is.
        pub fn toggleBreakpoint(ed: *Self) !bool {
            const caret = ed.sels.items[ed.primary].head;
            const line = ed.store.lineOf(caret);
            const ls = ed.store.lineStart(line);
            const le = ls + ed.store.line(line).len;
            if (ls >= ed.store.len()) return false; // the empty last line at the end of the text: no byte to mark

            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(core.Decoration) = .empty;
            var found = false;
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind == .breakpoint and d.start >= ls and d.start <= le) {
                    found = true;
                    continue;
                }
                try items.append(a, d);
            }
            if (!found) try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .breakpoint });
            try ed.setDecorations(.debug, items.items);
            return !found;
        }

        /// Removes the breakpoint on `line` (1-based), if there is one, and says whether one was removed. The caret, the selections, the
        /// current buffer and every other mark stay as they are (the `execution` mark too).
        pub fn removeBreakpointLine(ed: *Self, line: u32) !bool {
            if (line == 0) return false;
            const index: usize = line - 1;
            if (index >= ed.store.lineCount()) return false;
            const ls = ed.store.lineStart(index);
            const le = ls + ed.store.line(index).len;

            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(core.Decoration) = .empty;
            var found = false;
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind == .breakpoint and d.start >= ls and d.start <= le) {
                    found = true;
                    continue;
                }
                try items.append(a, d);
            }
            if (found) try ed.setDecorations(.debug, items.items);
            return found;
        }

        /// A number for "did the breakpoints change" checks, with no allocation: a hash of the lines that have one (not of their byte
        /// offsets, which move when text on the same line changes), or 0 when there is no breakpoint at all.
        pub fn breakpointsHash(ed: *const Self) u64 {
            var any = false;
            var h = std.hash.Wyhash.init(0x9e3779b9);
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind != .breakpoint) continue;
                any = true;
                var line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
                h.update(std.mem.asBytes(&line));
            }
            if (!any) return 0;
            return h.final();
        }

        /// The lines that have a breakpoint, 1-based, ascending. The caller frees the slice.
        pub fn breakpointLines(ed: *const Self, gpa: std.mem.Allocator) ![]u32 {
            var lines: std.ArrayList(u32) = .empty;
            errdefer lines.deinit(gpa);
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind != .breakpoint) continue;
                const line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
                var seen = false;
                for (lines.items) |l| {
                    if (l == line) seen = true;
                }
                if (!seen) try lines.append(gpa, line);
            }
            std.mem.sort(u32, lines.items, {}, std.sort.asc(u32));
            return lines.toOwnedSlice(gpa);
        }

        /// Marks the line (1-based) the debugger has stopped at, replacing any earlier mark, or clears it with null. A line past the end of the
        /// text clears it. The caret does not move. The breakpoints are left as they are.
        pub fn setExecutionLine(ed: *Self, line: ?usize) !void {
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(core.Decoration) = .empty;
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind == .execution) continue;
                try items.append(a, d);
            }
            if (line) |l| {
                if (l >= 1 and l - 1 < ed.store.lineCount()) {
                    const ls = ed.store.lineStart(l - 1);
                    if (ls < ed.store.len()) try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .execution });
                }
            }
            try ed.setDecorations(.debug, items.items);
        }

        /// The line (1-based) the debugger has stopped at, if marked.
        pub fn executionLine(ed: *const Self) ?usize {
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind == .execution) return ed.store.lineOf(d.start) + 1;
            }
            return null;
        }
    };
}
