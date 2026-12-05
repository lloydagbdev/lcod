const std = @import("std");
const core = @import("root.zig");

const vcs = @import("vcs");

pub fn MarksOf(comptime Self: type) type {
    return struct {
        const Marks = @This();
        const DetailField = enum { condition, log_message };

        /// What one breakpoint is, for [`breakpointInfos`](#breakpointInfos): its 1-based line and its details, borrowed from the buffer.
        pub const BreakpointInfo = struct {
            line: u32,
            condition: []const u8 = "",
            log_message: []const u8 = "",
        };

        /// One user mark of a buffer: its 1-based line and its note (borrowed from the buffer).
        pub const MarkEntry = struct {
            line: u32,
            note: []const u8 = "",
            meta: core.MarkMeta = .{},
        };

        /// A mark to put in a buffer (`applyUserMarks`): a 1-based line and its note.
        pub const MarkSpec = struct {
            line: u32,
            note: []const u8 = "",
            meta: core.MarkMeta = .{},
        };

        /// What `addMarkWithMeta` did.
        pub const AddResult = enum { added, exists, no_line };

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

        // ---- user marks (`runtime_marks.zig`) ----

        /// Toggles a user mark on the line of the primary caret and says whether there is one now. It is a line mark like a
        /// breakpoint, but of the `mark` owner and the `.user_mark` kind, so one can be on a line with a breakpoint. Its note,
        /// if any, is keyed by the decoration's id and forgotten when the mark goes. The last empty line has no byte to mark:
        /// nothing is set and the answer is false.
        pub fn toggleUserMark(ed: *Self) !bool {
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
            for (ed.decos.get(.mark).items) |d| {
                if (d.kind == .user_mark and d.start >= ls and d.start <= le) {
                    found = true;
                    Marks.forgetMarkNote(ed, d.id);
                    continue;
                }
                try items.append(a, d);
            }
            if (!found) {
                try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .user_mark, .id = Marks.nextMarkId(ed) });
            }
            try ed.setDecorations(.mark, items.items);
            return !found;
        }

        /// Removes the user mark on `line` (1-based), if there is one, and says whether one was removed. Its note is forgotten.
        pub fn removeUserMarkLine(ed: *Self, line: u32) !bool {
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
            for (ed.decos.get(.mark).items) |d| {
                if (d.kind == .user_mark and d.start >= ls and d.start <= le) {
                    found = true;
                    Marks.forgetMarkNote(ed, d.id);
                    continue;
                }
                try items.append(a, d);
            }
            if (found) try ed.setDecorations(.mark, items.items);
            return found;
        }

        /// Sets (empty text clears) the note of the mark on `line` (1-based), creating the mark when there is none, and says
        /// whether there is a mark there now. The text is copied.
        pub fn setMarkNote(ed: *Self, line: u32, text: []const u8) !bool {
            const id = (Marks.userMarkIdOnLine(ed, line) orelse (try Marks.addUserMarkOnLine(ed, line))) orelse return false;
            const gpa = ed.store.gpa;
            const at = Marks.markNoteIndex(ed, id);
            if (text.len == 0) {
                if (at) |i| {
                    gpa.free(ed.mark_notes.items[i].note);
                    ed.mark_notes.items[i].note = &.{};
                    // an entry that says nothing else goes with its note
                    if (ed.mark_notes.items[i].plain()) _ = ed.mark_notes.orderedRemove(i);
                }
            } else {
                const copy = try gpa.dupe(u8, text);
                if (at) |i| {
                    gpa.free(ed.mark_notes.items[i].note);
                    ed.mark_notes.items[i].note = copy;
                } else {
                    ed.mark_notes.append(gpa, .{ .id = id, .note = copy }) catch |err| {
                        gpa.free(copy);
                        return err;
                    };
                }
            }
            ed.version_counter +%= 1;
            return true;
        }

        /// Puts a mark with `note` and `meta` (who made it, what it is) on `line` (1-based) unless the line has one: `exists` then, and nothing changes, so an agent never
        /// overwrites a mark of the person's. `no_line` for a line the text does not have or the empty last line. The strings are copied.
        pub fn addMarkWithMeta(ed: *Self, line: u32, note: []const u8, meta: core.MarkMeta) !AddResult {
            if (Marks.userMarkIdOnLine(ed, line) != null) return .exists;
            const id = (try Marks.addUserMarkOnLine(ed, line)) orelse return .no_line;
            errdefer _ = Marks.removeUserMarkLine(ed, line) catch {};
            const entry = try Marks.makeNote(ed.store.gpa, id, note, meta);
            errdefer entry.deinit(ed.store.gpa);
            if (!entry.plain() or note.len > 0) try ed.mark_notes.append(ed.store.gpa, entry) else entry.deinit(ed.store.gpa);
            ed.version_counter +%= 1;
            return .added;
        }

        fn makeNote(gpa: std.mem.Allocator, id: u32, note: []const u8, meta: core.MarkMeta) !core.MarkNote {
            const n = try gpa.dupe(u8, note);
            errdefer gpa.free(n);
            const a = try gpa.dupe(u8, meta.author);
            errdefer gpa.free(a);
            const src = try gpa.dupe(u8, meta.source);
            return .{ .id = id, .note = n, .author = a, .source = src, .author_kind = meta.author_kind, .kind = meta.kind, .status = meta.status, .created = meta.created };
        }

        /// Sets the status of the mark on `line` (1-based); a mark with no note entry of its own (the person's plain pin) gets one with the default meta and the new
        /// status. False when there is no mark on the line. Moves the version like the other mark changes.
        pub fn setMarkStatus(ed: *Self, line: u32, status: core.MarkStatus) !bool {
            const id = Marks.userMarkIdOnLine(ed, line) orelse return false;
            const gpa = ed.store.gpa;
            if (Marks.markNoteIndex(ed, id)) |i| {
                ed.mark_notes.items[i].status = status;
            } else {
                // the person's plain pin had no entry: it gets one, with the default meta and the new status
                const entry = try Marks.makeNote(gpa, id, "", .{ .status = status });
                ed.mark_notes.append(gpa, entry) catch |err| {
                    entry.deinit(gpa);
                    return err;
                };
            }
            ed.version_counter +%= 1;
            return true;
        }

        /// The meta of the mark on `line` (1-based), borrowed: null when there is no mark; the default (the person's pin) when it has none of its own.
        pub fn markMetaOnLine(ed: *const Self, line: u32) ?core.MarkMeta {
            const id = Marks.userMarkIdOnLine(ed, line) orelse return null;
            const at = Marks.markNoteIndex(ed, id) orelse return .{};
            return Marks.metaOf(ed.mark_notes.items[at]);
        }

        fn metaOf(m: core.MarkNote) core.MarkMeta {
            return .{ .author_kind = m.author_kind, .author = m.author, .source = m.source, .kind = m.kind, .status = m.status, .created = m.created };
        }

        /// Whether the user mark `id` was made by an agent (the gutter draws it apart).
        pub fn userMarkIsAgent(ed: *const Self, id: u32) bool {
            const at = Marks.markNoteIndex(ed, id) orelse return false;
            return ed.mark_notes.items[at].author_kind == .agent;
        }

        /// The note of the mark on `line` (1-based), borrowed; "" when there is no mark or it has none.
        pub fn markNoteOnLine(ed: *const Self, line: u32) []const u8 {
            const id = Marks.userMarkIdOnLine(ed, line) orelse return "";
            const at = Marks.markNoteIndex(ed, id) orelse return "";
            return ed.mark_notes.items[at].note;
        }

        /// The id of the user mark on `line` (1-based), if there is one.
        pub fn userMarkIdOnLine(ed: *const Self, line: u32) ?u32 {
            if (line == 0) return null;
            const index: usize = line - 1;
            if (index >= ed.store.lineCount()) return null;
            const ls = ed.store.lineStart(index);
            const le = ls + ed.store.line(index).len;
            for (ed.decos.get(.mark).items) |d| {
                if (d.kind == .user_mark and d.start >= ls and d.start <= le) return d.id;
            }
            return null;
        }

        /// Every user mark of the buffer, by line, with its note borrowed. The caller frees the slice.
        pub fn userMarkEntries(ed: *const Self, gpa: std.mem.Allocator) ![]MarkEntry {
            var out: std.ArrayList(MarkEntry) = .empty;
            errdefer out.deinit(gpa);
            for (ed.decos.get(.mark).items) |d| {
                if (d.kind != .user_mark) continue;
                const line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
                var seen = false;
                for (out.items) |m| {
                    if (m.line == line) seen = true;
                }
                if (seen) continue;
                const at = Marks.markNoteIndex(ed, d.id);
                const note = if (at) |i| ed.mark_notes.items[i].note else "";
                try out.append(gpa, .{ .line = line, .note = note, .meta = if (at) |i| Marks.metaOf(ed.mark_notes.items[i]) else .{} });
            }
            std.mem.sort(MarkEntry, out.items, {}, struct {
                fn less(_: void, a: MarkEntry, b: MarkEntry) bool {
                    return a.line < b.line;
                }
            }.less);
            return out.toOwnedSlice(gpa);
        }

        /// How many user marks the buffer has.
        pub fn userMarkCount(ed: *const Self) usize {
            var n: usize = 0;
            for (ed.decos.get(.mark).items) |d| {
                if (d.kind == .user_mark) n += 1;
            }
            return n;
        }

        /// Takes every user mark off the buffer, with its note.
        pub fn clearUserMarks(ed: *Self) !void {
            if (ed.decos.get(.mark).items.len == 0 and ed.mark_notes.items.len == 0) return;
            try ed.setDecorations(.mark, &.{});
            for (ed.mark_notes.items) |m| m.deinit(ed.store.gpa);
            ed.mark_notes.clearRetainingCapacity();
        }

        /// Replaces the buffer's user marks with `marks` (a line past the end of the text, or the empty last line, is dropped),
        /// keeping each note. The ids are new: they belong to this buffer.
        pub fn applyUserMarks(ed: *Self, marks: []const MarkSpec) !void {
            if (marks.len == 0) return ed.clearUserMarks();
            const gpa = ed.store.gpa;
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(core.Decoration) = .empty;
            var notes: std.ArrayList(core.MarkNote) = .empty;
            errdefer {
                for (notes.items) |m| m.deinit(gpa);
                notes.deinit(gpa);
            }
            for (marks) |m| {
                if (m.line == 0) continue;
                const index: usize = m.line - 1;
                if (index >= ed.store.lineCount()) continue;
                const ls = ed.store.lineStart(index);
                if (ls >= ed.store.len()) continue; // no byte to mark: the empty last line
                var seen = false;
                for (items.items) |d| {
                    if (d.start == ls) seen = true;
                }
                if (seen) continue;
                const id = Marks.nextMarkId(ed);
                try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .user_mark, .id = id });
                const entry = try Marks.makeNote(gpa, id, m.note, m.meta);
                if (entry.plain() and m.note.len == 0) {
                    entry.deinit(gpa);
                } else {
                    notes.append(gpa, entry) catch |err| {
                        entry.deinit(gpa);
                        return err;
                    };
                }
            }
            try ed.setDecorations(.mark, items.items);
            for (ed.mark_notes.items) |m| m.deinit(gpa);
            ed.mark_notes.deinit(gpa);
            ed.mark_notes = notes;
        }

        fn nextMarkId(ed: *Self) u32 {
            const id = ed.next_mark_id;
            ed.next_mark_id +%= 1;
            if (ed.next_mark_id == 0) ed.next_mark_id = 1;
            return id;
        }

        fn addUserMarkOnLine(ed: *Self, line: u32) !?u32 {
            if (line == 0) return null;
            const index: usize = line - 1;
            if (index >= ed.store.lineCount()) return null;
            const ls = ed.store.lineStart(index);
            if (ls >= ed.store.len()) return null;
            var arena: std.heap.ArenaAllocator = .init(ed.store.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var items: std.ArrayList(core.Decoration) = .empty;
            for (ed.decos.get(.mark).items) |d| try items.append(a, d);
            const id = Marks.nextMarkId(ed);
            try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .user_mark, .id = id });
            try ed.setDecorations(.mark, items.items);
            return id;
        }

        fn markNoteIndex(ed: *const Self, id: u32) ?usize {
            for (ed.mark_notes.items, 0..) |m, i| {
                if (m.id == id) return i;
            }
            return null;
        }

        fn forgetMarkNote(ed: *Self, id: u32) void {
            const at = Marks.markNoteIndex(ed, id) orelse return;
            const m = ed.mark_notes.orderedRemove(at);
            m.deinit(ed.store.gpa);
        }

        /// Toggles a breakpoint on the line of the primary caret and says whether there is one now. A line mark that moves with the text (it is
        /// a `debug` decoration covering the first byte of the line, `[line start, line start + 1)`; the newline counts as a byte, so an empty line
        /// can have one). The decoration carries an id (never 0) that survives edits: the breakpoint's condition and log message are keyed by it.
        /// Taking the breakpoint off forgets them. The last line, when it is empty and at the end of the text, has no byte to mark: nothing is
        /// set and the answer is false. The `execution` mark, if there is one, is left as it is.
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
                    Marks.forgetBreakpointDetail(ed, d.id);
                    continue;
                }
                try items.append(a, d);
            }
            if (!found) {
                const id = ed.next_breakpoint_id;
                ed.next_breakpoint_id +%= 1;
                if (ed.next_breakpoint_id == 0) ed.next_breakpoint_id = 1;
                try items.append(a, .{ .start = ls, .end = ls + 1, .kind = .breakpoint, .id = id });
            }
            try ed.setDecorations(.debug, items.items);
            return !found;
        }

        /// Removes the breakpoint on `line` (1-based), if there is one, and says whether one was removed. Its details are forgotten. The caret,
        /// the selections, the current buffer and every other mark stay as they are (the `execution` mark too).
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
                    Marks.forgetBreakpointDetail(ed, d.id);
                    continue;
                }
                try items.append(a, d);
            }
            if (found) try ed.setDecorations(.debug, items.items);
            return found;
        }

        /// Sets (empty text clears) the condition of the breakpoint on `line` (1-based), and says whether there was one. The text is copied.
        /// An empty condition on a breakpoint with no log message leaves no detail behind.
        pub fn setBreakpointCondition(ed: *Self, line: u32, text: []const u8) !bool {
            return Marks.setBreakpointDetail(ed, line, .condition, text);
        }

        /// Sets (empty text clears) the log message of the breakpoint on `line` (1-based), making it a logpoint, and says whether there was one.
        /// The text is copied.
        pub fn setBreakpointLog(ed: *Self, line: u32, text: []const u8) !bool {
            return Marks.setBreakpointDetail(ed, line, .log_message, text);
        }

        /// The detail of the breakpoint whose decoration has `id`, borrowed; null when it has none.
        pub fn breakpointDetail(ed: *const Self, id: u32) ?core.BreakpointDetail {
            const at = Marks.detailIndex(ed, id) orelse return null;
            return ed.breakpoint_details.items[at];
        }

        fn detailIndex(ed: *const Self, id: u32) ?usize {
            for (ed.breakpoint_details.items, 0..) |d, i| {
                if (d.id == id) return i;
            }
            return null;
        }

        fn forgetBreakpointDetail(ed: *Self, id: u32) void {
            const at = Marks.detailIndex(ed, id) orelse return;
            const d = ed.breakpoint_details.orderedRemove(at);
            ed.store.gpa.free(d.condition);
            ed.store.gpa.free(d.log_message);
        }

        /// The id of the breakpoint on `line` (1-based), if there is one.
        fn breakpointIdOnLine(ed: *const Self, line: u32) ?u32 {
            if (line == 0) return null;
            const index: usize = line - 1;
            if (index >= ed.store.lineCount()) return null;
            const ls = ed.store.lineStart(index);
            const le = ls + ed.store.line(index).len;
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind == .breakpoint and d.start >= ls and d.start <= le) return d.id;
            }
            return null;
        }

        fn setBreakpointDetail(ed: *Self, line: u32, field: DetailField, text: []const u8) !bool {
            const id = Marks.breakpointIdOnLine(ed, line) orelse return false;
            const gpa = ed.store.gpa;
            const at = Marks.detailIndex(ed, id);
            if (at == null and text.len == 0) return true; // nothing there to clear
            const copy = try gpa.dupe(u8, text);
            if (at) |i| {
                const d = &ed.breakpoint_details.items[i];
                const slot = switch (field) {
                    .condition => &d.condition,
                    .log_message => &d.log_message,
                };
                gpa.free(slot.*);
                slot.* = copy;
                // A detail with neither a condition nor a message says nothing: keep none.
                if (d.condition.len == 0 and d.log_message.len == 0) {
                    gpa.free(d.condition);
                    gpa.free(d.log_message);
                    _ = ed.breakpoint_details.orderedRemove(i);
                }
            } else {
                ed.breakpoint_details.append(gpa, .{
                    .id = id,
                    .condition = if (field == .condition) copy else &.{},
                    .log_message = if (field == .log_message) copy else &.{},
                }) catch |err| {
                    gpa.free(copy);
                    return err;
                };
            }
            ed.version_counter +%= 1;
            return true;
        }

        /// A number for "did the breakpoints change" checks, with no allocation: a hash of the lines that have one (not of their byte
        /// offsets, which move when text on the same line changes) and of their details, or 0 when there is no breakpoint at all.
        pub fn breakpointsHash(ed: *const Self) u64 {
            var any = false;
            var h = std.hash.Wyhash.init(0x9e3779b9);
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind != .breakpoint) continue;
                any = true;
                var line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
                h.update(std.mem.asBytes(&line));
                if (Marks.breakpointDetail(ed, d.id)) |detail| {
                    h.update(detail.condition);
                    h.update(detail.log_message);
                }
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

        /// Every breakpoint, 1-based lines ascending, with its details borrowed from the buffer (`condition` and `log_message` empty when it
        /// has none). The caller frees the slice; the strings stay the buffer's.
        pub fn breakpointInfos(ed: *const Self, gpa: std.mem.Allocator) ![]BreakpointInfo {
            var infos: std.ArrayList(BreakpointInfo) = .empty;
            errdefer infos.deinit(gpa);
            for (ed.decos.get(.debug).items) |d| {
                if (d.kind != .breakpoint) continue;
                const line: u32 = @intCast(ed.store.lineOf(d.start) + 1);
                var seen = false;
                for (infos.items) |info| {
                    if (info.line == line) seen = true;
                }
                if (seen) continue;
                const detail = Marks.breakpointDetail(ed, d.id);
                try infos.append(gpa, .{
                    .line = line,
                    .condition = if (detail) |x| x.condition else "",
                    .log_message = if (detail) |x| x.log_message else "",
                });
            }
            std.mem.sort(BreakpointInfo, infos.items, {}, struct {
                fn less(_: void, a: BreakpointInfo, b: BreakpointInfo) bool {
                    return a.line < b.line;
                }
            }.less);
            return infos.toOwnedSlice(gpa);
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
