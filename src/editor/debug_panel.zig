//! The debug pane's data: what a host paints in a dock while a program is stopped (docs/design-debug-pane.md). Plain rows with the text already made; no
//! layout, no colours, no keys (rule 2). Filled by `Runtime.fillDebugPanel` from the debug session; the actions that change what it shows are
//! `Command.debug_inspect`.
const std = @import("std");

/// One frame of the call stack, innermost first.
pub const FrameRow = struct {
    /// "name  file:line" (the file's base name), or just the name for a frame with no source.
    text: []const u8,
    /// The frame the user looks at: the execution mark and the variables are its.
    selected: bool,
};

pub const ThreadRow = struct {
    /// "name (id)".
    text: []const u8,
    id: i64,
    selected: bool,
};

/// One row of the variables section: a scope's header, or a variable under it (nested to any depth the user expanded).
pub const VariableRow = struct {
    pub const Kind = enum { scope, variable };
    kind: Kind,
    /// 0 for a scope, 1 for its variables, 2 for their children...
    depth: u8,
    /// What `Command.debug_inspect.toggle_variable` takes: a scope's or a variable's reference; 0 for a variable with no children.
    reference: i64,
    name: []const u8,
    /// "" for a scope.
    value: []const u8,
    type_name: []const u8,
    /// It has children that can be shown.
    expandable: bool,
    expanded: bool,
    /// Its children were asked for and have not arrived yet.
    loading: bool,
};

pub const WatchRow = struct {
    expression: []const u8,
    /// "" until it is evaluated at a stop (and after the program goes on).
    value: []const u8,
    type_name: []const u8,
    /// The adapter refused it: `value` is why.
    failed: bool,
};

/// One breakpoint of an open file, in the order of the files as they were opened and then by line (the list's order; `goto_breakpoint` and `remove_breakpoint` take its index).
pub const BreakpointRow = struct {
    /// "a.zig:8": the file's base name and the 1-based line.
    text: []const u8,
    /// The file, as the runtime knows it (a buffer with no file has no row: the adapter cannot be told of it).
    path: []const u8,
    line: u32,
    /// The adapter did not say it could not place it (`Session.breakpointVerified`); true with no session.
    verified: bool,
    /// The breakpoint's condition, "" when it has none (a conditional breakpoint stops only when it is true).
    condition: []const u8 = "",
    /// The breakpoint's log message, "" when it has none (a logpoint prints it to the console and does not stop).
    log_message: []const u8 = "",
};

/// A line of the debug console: what was typed, or the answer.
pub const ConsoleRow = struct { input: bool, text: []const u8 };

pub const Panel = struct {
    arena: std.heap.ArenaAllocator,
    /// There is a debug session at all (any state but `off`); a host shows its "not debugging" state otherwise.
    active: bool = false,
    /// The program is stopped: only then are frames, threads and variables there.
    stopped: bool = false,
    /// The program takes typed lines (`debug_inspect` `program_input`).
    takes_input: bool = false,
    frames: []const FrameRow = &.{},
    /// The adapter has more frames than are listed.
    frames_truncated: bool = false,
    /// Listed only when there is more than one thread.
    threads: []const ThreadRow = &.{},
    variables: []const VariableRow = &.{},
    watches: []const WatchRow = &.{},
    /// Every breakpoint of the open files, with or without a session (the list is the user's, not the session's).
    breakpoints: []const BreakpointRow = &.{},
    console: []const ConsoleRow = &.{},
    /// What the debugged program printed, as the session keeps it (the last pieces).
    output: []const []const u8 = &.{},

    pub fn init(gpa: std.mem.Allocator) Panel {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(p: *Panel) void {
        p.arena.deinit();
    }

    /// Forgets the rows (the host's copies are the next fill's to make); keeps the memory.
    pub fn reset(p: *Panel) void {
        _ = p.arena.reset(.retain_capacity);
        const arena = p.arena;
        p.* = .{ .arena = arena };
    }
};
