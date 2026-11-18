//! Expanding the selection by the syntax tree, and shrinking it back. `expand_selection` grows every selection to the next larger piece
//! (`syntax.structure.expandFrom`: a name, the inside of its call, the call with its parentheses, the whole statement, ...). The runtime
//! remembers the selections before each step so `shrink_selection` can go back down exactly: only while the selections are still the ones
//! the last expansion made. Any other command forgets the steps (`afterCommand`), so a shrink after typing or moving does nothing.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");

/// One step: the selections before it and the ones it made.
pub const Step = struct {
    before: []core.Selection,
    after: []core.Selection,
};

pub const State = struct {
    /// Of this buffer only; a step is dropped when the buffer is another one.
    id: ?core.BufferId = null,
    steps: std.ArrayList(Step) = .empty,

    pub fn deinit(st: *State, gpa: std.mem.Allocator) void {
        st.clear(gpa);
        st.steps.deinit(gpa);
    }

    pub fn clear(st: *State, gpa: std.mem.Allocator) void {
        for (st.steps.items) |step| {
            gpa.free(step.before);
            gpa.free(step.after);
        }
        st.steps.clearRetainingCapacity();
        st.id = null;
    }
};

/// `expand_selection`: each selection becomes the next range up the tree (anchor at its start, head at its end); one that cannot grow stays.
/// With no tree, or when nothing grew, nothing happens and no step is remembered. Selections that grow into each other merge, as selections do.
pub fn expand(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// `shrink_selection`: goes back to the selections before the last expansion, if the selections now are exactly the ones it made.
pub fn shrink(rt: *Runtime) Runtime.Error!void {
    _ = rt;
    @panic("TODO");
}

/// Called after every command that is not `expand_selection` or `shrink_selection`: the remembered steps go.
pub fn afterCommand(rt: *Runtime, cmd: core.Command) void {
    _ = rt;
    _ = cmd;
    // TODO
}

/// Whether `expand_selection` can do something (the buffer has a tree), and whether `shrink_selection` can (a step is remembered and the
/// selections are the ones it made).
pub fn canExpand(rt: *const Runtime) bool {
    _ = rt;
    return false; // TODO
}

pub fn canShrink(rt: *const Runtime) bool {
    _ = rt;
    return false; // TODO
}
