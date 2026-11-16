const std = @import("std");
const core = @import("root.zig");

pub fn MarksOf(comptime Self: type) type {
    return struct {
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
