//! Expanding the selection by the syntax tree, and shrinking it back. `expand_selection` grows every selection to the next larger piece
//! (`syntax.structure.expandFrom`: a name, the inside of its call, the call with its parentheses, the whole statement, ...). The runtime
//! remembers the selections before each step so `shrink_selection` can go back down exactly: only while the selections are still the ones
//! the last expansion made. Any other command forgets the steps (`afterCommand`), so a shrink after typing or moving does nothing.
const std = @import("std");
const core = @import("root.zig");
const Runtime = @import("runtime.zig").Runtime;
const runtime_syntax = @import("runtime_syntax.zig");
const syntax = @import("syntax");

/// One step: the selections before it and the ones it made, and which one was primary on each side.
pub const Step = struct {
    before: []core.Selection,
    after: []core.Selection,
    primary_before: usize = 0,
    primary_after: usize = 0,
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
    const id = rt.ws.currentId();
    const ed = rt.ws.current();
    const tree = runtime_syntax.treeOf(rt, id, ed) orelse return;
    if (rt.expand.id) |remembered| {
        if (remembered != id) rt.expand.clear(rt.gpa);
    }

    const old = ed.selections();
    const grown = try rt.gpa.alloc(core.Selection, old.len);
    defer rt.gpa.free(grown);

    const primary_before = ed.primary;
    var grew = false;
    for (old, grown) |s, *g| {
        if (syntax.structure.expandFrom(tree.sx, tree.src, s.start(), s.end())) |r| {
            g.* = .{ .anchor = r.start, .head = r.end };
            grew = true;
        } else {
            g.* = s;
        }
    }
    if (!grew) return;

    // `setSelections` mutates the buffer's own list, so the one to go back to is copied first.
    const before = try rt.gpa.dupe(core.Selection, old);
    errdefer rt.gpa.free(before);
    try ed.setSelections(grown, @min(primary_before, grown.len - 1));
    const after = try rt.gpa.dupe(core.Selection, ed.selections());
    errdefer rt.gpa.free(after);
    try rt.expand.steps.append(rt.gpa, .{
        .before = before,
        .after = after,
        .primary_before = primary_before,
        .primary_after = ed.primary,
    });
    rt.expand.id = id;
}

/// `shrink_selection`: goes back to the selections before the last expansion, if the selections now are exactly the ones it made.
pub fn shrink(rt: *Runtime) Runtime.Error!void {
    if (!canShrink(rt)) return;
    const step = rt.expand.steps.pop() orelse return;
    defer rt.gpa.free(step.before);
    defer rt.gpa.free(step.after);
    try rt.ws.current().setSelections(step.before, step.primary_before);
}

/// Called after every command that is not `expand_selection` or `shrink_selection`: the remembered steps go.
pub fn afterCommand(rt: *Runtime, cmd: core.Command) void {
    switch (cmd) {
        .expand_selection, .shrink_selection => {},
        else => rt.expand.clear(rt.gpa),
    }
}

/// Whether `expand_selection` can do something (the buffer has a tree), and whether `shrink_selection` can (a step is remembered and the
/// selections are the ones it made).
pub fn canExpand(rt: *const Runtime) bool {
    const id = rt.ws.currentId();
    return runtime_syntax.treeOf(rt, id, rt.ws.current()) != null;
}

pub fn canShrink(rt: *const Runtime) bool {
    if (rt.expand.steps.items.len == 0) return false;
    if (rt.expand.id == null or rt.expand.id.? != rt.ws.currentId()) return false;
    const step = rt.expand.steps.items[rt.expand.steps.items.len - 1];
    const now = rt.ws.current().selections();
    if (now.len != step.after.len) return false;
    for (now, step.after) |a, b| {
        if (a.anchor != b.anchor or a.head != b.head) return false;
    }
    return true;
}
