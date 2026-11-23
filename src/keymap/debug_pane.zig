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
    console,
    output,

    /// The tab's text: "Stack", "Variables", "Watch", "Console", "Output".
    pub fn label(s: Section) []const u8 {
        _ = s;
        @panic("TODO");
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

/// A key the pane understands: the host maps its own keys (the arrows, Tab, Enter, Delete, `a` and `e`) to these.
pub const Key = enum { up, down, left, right, page_up, page_down, home, end, next_section, prev_section, enter, delete, add_watch, evaluate };

/// What the host does after a key.
pub const Effect = union(enum) {
    none,
    /// Run this `Command.debug_inspect`.
    run: editor.DebugInspect,
    /// Open the prompt for a watch expression (the host then runs `.watch_add` with the text).
    ask_watch,
    /// Open the prompt for an expression to evaluate in the console (the host then runs `.eval`).
    ask_eval,
};

pub const View = struct {
    /// The sections in tab order, `current` marks the shown one.
    current: Section,
    /// At most `rows` lines (the host's room, header excluded), starting at the scroll position, the cursor's line among them.
    lines: []const Line,
    /// Shown instead of lines when there are none: "not debugging", "not stopped", "no watches", "empty"... Never empty when `lines` is.
    note: []const u8,
};

pub const Pane = struct {
    section: Section = .stack,
    /// The row index inside the section (0-based; clamped to the section's rows at each use).
    cursor: usize = 0,
    /// The first row shown.
    top: usize = 0,

    /// How many rows the section has for this panel.
    pub fn rowCount(p: *const Pane, panel: *const editor.DebugPanel) usize {
        _ = .{ p, panel };
        @panic("TODO");
    }

    /// A key; `rows` is how many rows the host can show (the page keys move by it, and the scroll keeps the cursor in view).
    pub fn key(p: *Pane, panel: *const editor.DebugPanel, k: Key, rows: usize) Effect {
        _ = .{ p, panel, k, rows };
        @panic("TODO");
    }

    /// The rows to draw, as lines made in `frame`'s memory.
    pub fn view(p: *Pane, frame: std.mem.Allocator, panel: *const editor.DebugPanel, rows: usize) !View {
        _ = .{ p, frame, panel, rows };
        @panic("TODO");
    }
};
