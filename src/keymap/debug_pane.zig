//! The debug pane's model, shared by both hosts (docs/design-debug-pane.md): one section at a time (call stack, variables, watch, console, program
//! output), a row cursor, and what a key does to it. Pure: it reads an `editor.DebugPanel` (filled by `Runtime.fillDebugPanel`) and answers with an
//! `Effect` the host carries out (a `Command.debug_inspect`, or a prompt for a watch expression / an expression to evaluate). The host draws `view`; it
//! owns no colours here, only `Tone`s. The tests in `debug_pane_test.zig` are the specification.
const std = @import("std");
const editor = @import("editor");

pub const Section = enum {
    stack,
    variables,
    watch,
    breakpoints,
    console,
    output,

    /// The tab's text: "Stack", "Variables", "Watch", "Breakpoints", "Console", "Output".
    pub fn label(s: Section) []const u8 {
        return switch (s) {
            .stack => "Stack",
            .variables => "Variables",
            .watch => "Watch",
            .breakpoints => "Breakpoints",
            .console => "Console",
            .output => "Output",
        };
    }
};

pub const Tone = enum {
    normal,
    /// The frame or thread the user looks at.
    selected,
    /// Scope headers' details, notes ("not stopped"), what is not a value.
    dim,
    /// A watch the adapter refused.
    failed,
    /// What the user typed in the console.
    input,
};

pub const Line = struct {
    text: []const u8,
    tone: Tone,
    /// The row the cursor is on (the host marks it; only when the pane has the focus does it matter).
    cursor: bool,
};

/// A key the pane understands: the host maps its own keys (the arrows, Tab, Enter, Delete, `a`, `e`, `c` and `l`) to these.
pub const Key = enum { up, down, left, right, page_up, page_down, home, end, next_section, prev_section, enter, delete, add_watch, evaluate, condition, log_message, input };

/// What the host does after a key.
pub const Effect = union(enum) {
    none,
    /// Run this `Command.debug_inspect`.
    run: editor.DebugInspect,
    /// Open the prompt for a watch expression (the host then runs `.watch_add` with the text).
    ask_watch,
    /// Open the prompt for an expression to evaluate in the console (the host then runs `.eval`).
    ask_eval,
    /// Open the prompt for the condition of breakpoint `index` of the list (prefilled with the one it has; the host then runs `.breakpoint_condition`, an empty text clears).
    ask_condition: usize,
    /// Open the prompt for the log message of breakpoint `index` (prefilled; the host then runs `.breakpoint_log`).
    ask_log: usize,
    /// Open the prompt for a line of the program's input (the host then runs `.program_input`; an empty line is sent too).
    ask_input,
};

pub const View = struct {
    /// The sections in tab order, `current` marks the shown one.
    current: Section,
    /// At most `rows` lines (the host's room, header excluded), starting at the scroll position, the cursor's line among them.
    lines: []const Line,
    /// Shown instead of lines when there are none: "not debugging", "not stopped", "no watches", "empty"... Never empty when `lines` is.
    note: []const u8,
};

const section_count = @typeInfo(Section).@"enum".field_names.len;

pub const Pane = struct {
    section: Section = .stack,
    /// The row index inside the section (0-based; clamped to the section's rows at each use).
    cursor: usize = 0,
    /// The first row shown.
    top: usize = 0,
    /// The output view stays on its last line, so that replies to typed input are seen. Moving up or to another section ends it.
    follow_output: bool = false,

    /// How many rows the section has for this panel.
    pub fn rowCount(p: *const Pane, panel: *const editor.DebugPanel) usize {
        if (p.section == .breakpoints) return panel.breakpoints.len; // the user's list: it needs no session
        if (!panel.active) return 0;
        return switch (p.section) {
            .breakpoints => unreachable,
            .stack => if (panel.stopped) panel.frames.len else 0,
            .variables => if (panel.stopped) panel.variables.len else 0,
            .watch => panel.watches.len,
            .console => panel.console.len,
            .output => outputLineCount(panel),
        };
    }

    /// A key; `rows` is how many rows the host can show (the page keys move by it, and the scroll keeps the cursor in view).
    pub fn key(p: *Pane, panel: *const editor.DebugPanel, k: Key, rows: usize) Effect {
        switch (k) {
            .next_section => {
                p.follow_output = false;
                p.section = @fromBackingInt(@intCast((@backingInt(p.section) + 1) % section_count));
                p.cursor = 0;
                p.top = 0;
                return .none;
            },
            .prev_section => {
                p.follow_output = false;
                p.section = @fromBackingInt(@intCast((@backingInt(p.section) + section_count - 1) % section_count));
                p.cursor = 0;
                p.top = 0;
                return .none;
            },
            else => {},
        }

        const count = p.rowCount(panel);
        if (count == 0) {
            p.cursor = 0;
        } else if (p.cursor >= count) {
            p.cursor = count - 1;
        }

        switch (k) {
            .up, .page_up, .home => p.follow_output = false,
            .end => p.follow_output = p.section == .output,
            else => {},
        }

        var effect: Effect = .none;
        switch (k) {
            .up => {
                if (p.cursor > 0) p.cursor -= 1;
            },
            .down => {
                if (count != 0 and p.cursor + 1 < count) p.cursor += 1;
            },
            .home => {
                p.cursor = 0;
            },
            .end => {
                p.cursor = if (count == 0) 0 else count - 1;
            },
            .page_up, .page_down => {
                const step = @max(rows, 1);
                if (k == .page_down) {
                    const last = if (count == 0) 0 else count - 1;
                    p.cursor = @min(p.cursor +| step, last);
                } else {
                    p.cursor = if (p.cursor > step) p.cursor - step else 0;
                }
            },
            .enter, .input => if (p.section == .output and panel.active and panel.takes_input) {
                p.follow_output = true;
                effect = .ask_input;
            } else if (k == .enter) {
                effect = enterEffect(p, panel);
            },
            .delete => {
                if (p.section == .breakpoints and p.cursor < panel.breakpoints.len) {
                    effect = .{ .run = .{ .remove_breakpoint = p.cursor } };
                } else if (p.section == .watch and panel.active and p.cursor < panel.watches.len) {
                    effect = .{ .run = .{ .watch_remove = p.cursor } };
                }
            },
            .left => effect = toggleEffect(p, panel, false),
            .right => effect = toggleEffect(p, panel, true),
            .add_watch => {
                if (panel.active) effect = .ask_watch;
            },
            .evaluate => {
                if (panel.active) effect = .ask_eval;
            },
            .condition => {
                if (p.section == .breakpoints and p.cursor < panel.breakpoints.len) effect = .{ .ask_condition = p.cursor };
            },
            .log_message => {
                if (p.section == .breakpoints and p.cursor < panel.breakpoints.len) effect = .{ .ask_log = p.cursor };
            },
            .next_section, .prev_section => unreachable,
        }
        p.follow(rows);
        return effect;
    }

    /// The rows to draw, as lines made in `frame`'s memory.
    pub fn view(p: *Pane, frame: std.mem.Allocator, panel: *const editor.DebugPanel, rows: usize) !View {
        const count = p.rowCount(panel);
        if (count == 0) {
            p.cursor = 0;
        } else if (p.cursor >= count) {
            p.cursor = count - 1;
        }
        if (p.follow_output and p.section == .output and count != 0) p.cursor = count - 1;
        p.follow(rows);

        const shown = if (rows == 0) 0 else @min(rows, count - p.top);
        const lines = try frame.alloc(Line, shown);
        errdefer frame.free(lines);
        for (lines, 0..) |*line, i| {
            const index = p.top + i;
            line.* = switch (p.section) {
                .stack => blk: {
                    const row = panel.frames[index];
                    break :blk .{
                        .text = row.text,
                        .tone = if (row.selected) .selected else .normal,
                        .cursor = index == p.cursor,
                    };
                },
                .variables => blk: {
                    const row = panel.variables[index];
                    break :blk .{
                        .text = try variableLine(frame, row),
                        .tone = .normal,
                        .cursor = index == p.cursor,
                    };
                },
                .watch => blk: {
                    const row = panel.watches[index];
                    break :blk .{
                        .text = try watchLine(frame, row),
                        .tone = if (row.failed) .failed else if (row.value.len == 0) .dim else .normal,
                        .cursor = index == p.cursor,
                    };
                },
                .breakpoints => blk: {
                    const row = panel.breakpoints[index];
                    const mark: []const u8 = if (!row.verified) "\u{25cb}" else if (row.log_message.len != 0) "\u{25c7}" else if (row.condition.len != 0) "\u{25c6}" else "\u{25cf}";
                    var text: std.ArrayList(u8) = .empty;
                    try text.print(frame, "{s} {s}", .{ mark, row.text });
                    if (row.condition.len != 0) try text.print(frame, "  if {s}", .{row.condition});
                    if (row.log_message.len != 0) try text.print(frame, "  log {s}", .{row.log_message});
                    break :blk .{
                        .text = text.items,
                        .tone = if (row.verified) .normal else .dim,
                        .cursor = index == p.cursor,
                    };
                },
                .console => blk: {
                    const row = panel.console[index];
                    break :blk if (row.input) .{
                        .text = try std.fmt.allocPrint(frame, "> {s}", .{row.text}),
                        .tone = .input,
                        .cursor = index == p.cursor,
                    } else .{
                        .text = row.text,
                        .tone = .normal,
                        .cursor = index == p.cursor,
                    };
                },
                .output => .{
                    .text = outputLineAt(panel, index),
                    .tone = .normal,
                    .cursor = index == p.cursor,
                },
            };
        }

        var note = sectionNote(p.section, panel);
        if (shown == 0 and note.len == 0) note = "no room";
        return .{ .current = p.section, .lines = lines, .note = note };
    }

    /// Keeps the cursor inside the `rows` shown, moving the scroll to it.
    fn follow(p: *Pane, rows: usize) void {
        if (rows == 0) {
            p.top = p.cursor;
            return;
        }
        if (p.cursor < p.top) {
            p.top = p.cursor;
        } else if (p.cursor - p.top >= rows) {
            p.top = p.cursor - rows + 1;
        }
    }
};

fn enterEffect(p: *const Pane, panel: *const editor.DebugPanel) Effect {
    return switch (p.section) {
        .breakpoints => if (p.cursor < panel.breakpoints.len) .{ .run = .{ .goto_breakpoint = p.cursor } } else .none,
        .stack => if (panel.active and panel.stopped and p.cursor < panel.frames.len)
            .{ .run = .{ .select_frame = p.cursor } }
        else
            .none,
        .variables => if (panel.active and panel.stopped and p.cursor < panel.variables.len) blk: {
            const row = panel.variables[p.cursor];
            if (!row.expandable or row.reference == 0) break :blk .none;
            break :blk .{ .run = .{ .toggle_variable = row.reference } };
        } else .none,
        .console => if (panel.active) .ask_eval else .none,
        .watch, .output => .none,
    };
}

/// Left closes the row under the cursor when it is open; Right opens it when it is closed.
fn toggleEffect(p: *const Pane, panel: *const editor.DebugPanel, open: bool) Effect {
    if (p.section != .variables) return .none;
    if (!panel.active or !panel.stopped) return .none;
    if (p.cursor >= panel.variables.len) return .none;
    const row = panel.variables[p.cursor];
    if (!row.expandable or row.reference == 0) return .none;
    if (open == row.expanded) return .none;
    return .{ .run = .{ .toggle_variable = row.reference } };
}

fn sectionNote(s: Section, panel: *const editor.DebugPanel) []const u8 {
    if (s == .breakpoints) return if (panel.breakpoints.len == 0) "no breakpoints (F9 toggles one)" else "";
    if (!panel.active) return "not debugging";
    return switch (s) {
        .breakpoints => unreachable,
        .stack => if (!panel.stopped)
            "not stopped"
        else if (panel.frames.len == 0)
            "no frames"
        else
            "",
        .variables => if (!panel.stopped)
            "not stopped"
        else if (panel.variables.len == 0)
            "no variables"
        else
            "",
        .watch => if (panel.watches.len == 0) "no watches (a adds one)" else "",
        .console => if (panel.console.len == 0) "nothing yet (e evaluates)" else "",
        .output => if (outputLineCount(panel) != 0) "" else if (panel.takes_input) "no output (i types a line)" else "no output",
    };
}

fn variableLine(frame: std.mem.Allocator, row: editor.DebugVariableRow) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(frame);
    const depth: usize = row.depth;
    try out.appendNTimes(frame, ' ', depth * 2);
    if (row.expanded) {
        try out.appendSlice(frame, "- ");
    } else if (row.expandable) {
        try out.appendSlice(frame, "+ ");
    } else {
        try out.appendSlice(frame, "  ");
    }
    try out.appendSlice(frame, row.name);
    if (row.loading) {
        try out.appendSlice(frame, "  (loading)");
    } else if (row.value.len != 0) {
        try out.appendSlice(frame, " = ");
        try out.appendSlice(frame, row.value);
    }
    if (row.type_name.len != 0) {
        try out.appendSlice(frame, "  ");
        try out.appendSlice(frame, row.type_name);
    }
    return out.toOwnedSlice(frame);
}

fn watchLine(frame: std.mem.Allocator, row: editor.DebugWatchRow) ![]const u8 {
    if (row.failed) return std.fmt.allocPrint(frame, "{s} = {s}", .{ row.expression, row.value });
    if (row.value.len == 0) return row.expression;
    if (row.type_name.len == 0) return std.fmt.allocPrint(frame, "{s} = {s}", .{ row.expression, row.value });
    return std.fmt.allocPrint(frame, "{s} = {s}  {s}", .{ row.expression, row.value, row.type_name });
}

/// The program's output pieces as lines: a line break ends a line, and an empty piece after it makes no line.
fn outputLineCount(panel: *const editor.DebugPanel) usize {
    var n: usize = 0;
    for (panel.output) |piece| {
        n += std.mem.count(u8, piece, "\n");
        if (piece.len != 0 and piece[piece.len - 1] != '\n') n += 1;
    }
    return n;
}

fn outputLineAt(panel: *const editor.DebugPanel, index: usize) []const u8 {
    var remaining = index;
    for (panel.output) |piece| {
        var start: usize = 0;
        var i: usize = 0;
        while (i <= piece.len) : (i += 1) {
            if (i != piece.len and piece[i] != '\n') continue;
            if (i == piece.len and i == start) break;
            if (remaining == 0) {
                const end = if (i > start and piece[i - 1] == '\r') i - 1 else i;
                return piece[start..end];
            }
            remaining -= 1;
            start = i + 1;
        }
    }
    return "";
}

/// The key a typed letter is in the pane: `a` adds a watch, `e` evaluates, `c` sets a breakpoint's condition, `l` its log message, `i` types a line for the program. Null for any other character.
pub fn charKey(cp: u21) ?Key {
    return switch (cp) {
        'a' => .add_watch,
        'e' => .evaluate,
        'c' => .condition,
        'l' => .log_message,
        'i' => .input,
        else => null,
    };
}
