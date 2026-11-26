//! What the shared pane commands do when a pane without a view (the window's terminal) has the focus (`docs/design-terminal.md`). The host here
//! is a stand-in over the cell layout.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

const Fake = struct {
    focused: bool = false,
    closed: usize = 0,
    exchanged: ?keymap.panes.Dir = null,
    resized: ?keymap.panes.Dir = null,
    lands_on: ?editor.ViewId = null,

    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn isFocused(ctx: *anyopaque) bool {
        return of(ctx).focused;
    }
    fn close(ctx: *anyopaque) void {
        of(ctx).closed += 1;
    }
    fn exchange(ctx: *anyopaque, dir: keymap.panes.Dir) bool {
        of(ctx).exchanged = dir;
        return true;
    }
    fn resize(ctx: *anyopaque, dir: keymap.panes.Dir, _: bool) bool {
        of(ctx).resized = dir;
        return true;
    }
    fn view(ctx: *anyopaque) ?editor.ViewId {
        return of(ctx).lands_on;
    }
    const table: keymap.panes.Backend.HostVTable = .{ .focused = isFocused, .close = close, .exchange = exchange, .resize = resize, .view = view };
};

const Fx = struct {
    rt: editor.Runtime,
    ui: Ui,
    fake: Fake,

    fn init(fx: *Fx) !void {
        fx.rt = try editor.Runtime.init(gpa, testing.io, ".", "t", "");
        fx.ui = .{ .terminal_supported = true };
        fx.fake = .{};
        fx.ui.setPaneArea(.{ .x = 0, .y = 0, .w = 100, .h = 40 }, 1);
        try fx.ui.syncPanes(gpa, &fx.rt);
        // two file panes, so that `view.close` would have something to close
        try fx.ui.paneAction(gpa, &fx.rt, .{ .split = .right });
        var backend = fx.ui.paneBackend();
        backend.host = .{ .ctx = &fx.fake, .vt = &Fake.table };
        fx.ui.pane_backend = backend;
    }

    fn deinit(fx: *Fx) void {
        fx.ui.deinit(gpa);
        fx.rt.deinit();
    }

    fn views(fx: *Fx) !usize {
        const v = try fx.rt.views(gpa);
        defer gpa.free(v);
        return v.len;
    }

    fn run(fx: *Fx, s: keymap.Shell) !void {
        try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = s });
    }
};

test "open and lock ask the host" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.run(.terminal_open);
    try testing.expectEqual(@as(?Ui.TerminalRequest, .{ .open = .down }), fx.ui.takeTerminalRequest());
    try testing.expect(fx.ui.takeTerminalRequest() == null);
    try fx.run(.terminal_lock);
    try testing.expect(fx.ui.takeTerminalRequest() == null); // no terminal has the focus
    try testing.expect(fx.ui.message.items.len > 0);
    fx.fake.focused = true;
    try fx.run(.terminal_lock);
    try testing.expectEqual(@as(?Ui.TerminalRequest, .lock), fx.ui.takeTerminalRequest());
}

test "a host without terminals says so and asks nothing" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.ui.terminal_supported = false;
    try fx.run(.terminal_open);
    try testing.expect(fx.ui.takeTerminalRequest() == null);
    try testing.expect(std.mem.indexOf(u8, fx.ui.message.items, "window editor") != null);
}

test "close with a terminal focused ends the terminal and keeps the file panes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.focused = true;
    const before = try fx.views();
    try fx.ui.paneAction(gpa, &fx.rt, .close);
    try testing.expectEqual(@as(usize, 1), fx.fake.closed);
    try testing.expectEqual(before, try fx.views());
}

test "split with a terminal focused opens another terminal, not a view" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.focused = true;
    const before = try fx.views();
    try fx.ui.paneAction(gpa, &fx.rt, .{ .split = .left });
    try testing.expectEqual(@as(?Ui.TerminalRequest, .{ .open = .left }), fx.ui.takeTerminalRequest());
    try testing.expectEqual(before, try fx.views());
}

test "focus, exchange and resize act on the terminal's pane" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.focused = true;
    const here = fx.rt.focusedView();
    // the file pane on the left of the core's focused one is not what moving left from a terminal means
    try fx.ui.paneAction(gpa, &fx.rt, .{ .focus = .left });
    try testing.expectEqual(here, fx.rt.focusedView());
    try fx.ui.paneAction(gpa, &fx.rt, .{ .exchange = .up });
    try testing.expectEqual(@as(?keymap.panes.Dir, .up), fx.fake.exchanged);
    try fx.ui.paneResizeBegin(gpa);
    _ = try fx.ui.paneKey(gpa, &fx.rt, .{ .arrow = .{ .dir = .down, .shift = false } });
    try testing.expectEqual(@as(?keymap.panes.Dir, .down), fx.fake.resized);
}

test "paste with a terminal focused goes to the terminal, and copy and cut leave the file alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.rt.run(.{ .insert = "text" });
    try fx.rt.run(.select_all);
    fx.fake.focused = true;
    try fx.ui.paste(gpa, &fx.rt);
    try testing.expectEqual(@as(?Ui.TerminalRequest, .paste), fx.ui.takeTerminalRequest());
    try fx.ui.cut(gpa, &fx.rt);
    try testing.expect(std.mem.indexOf(u8, fx.ui.message.items, "terminal") != null);
    const left = (try fx.rt.copyText(gpa)).?;
    defer gpa.free(left);
    try testing.expectEqualStrings("text", left);
}

test "a focus move out of a terminal tells the core which view it landed on" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const v = try fx.rt.views(gpa);
    defer gpa.free(v);
    const other = for (v) |info| {
        if (!info.focused) break info.id;
    } else return error.NoOtherView;
    fx.fake.focused = true;
    fx.fake.lands_on = other;
    try fx.ui.paneAction(gpa, &fx.rt, .{ .focus = .left });
    try testing.expectEqual(other, fx.rt.focusedView());
}

test "the bound view.close ends a focused terminal, even beside a single file pane" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.focused = true;
    const before = try fx.views();
    try fx.ui.runBinding(gpa, &fx.rt, .{ .editor = "view.close" });
    try testing.expectEqual(@as(usize, 1), fx.fake.closed);
    try testing.expectEqual(before, try fx.views());
    // and with one file pane, where the editor's own command is not available
    try fx.rt.run(.{ .view = .close });
    try fx.ui.runBinding(gpa, &fx.rt, .{ .editor = "view.close" });
    try testing.expectEqual(@as(usize, 2), fx.fake.closed);
}

test "copy with a terminal focused asks for the terminal's selection, and the file's is left alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    fx.fake.focused = true;
    try fx.ui.copy(gpa, &fx.rt);
    try testing.expectEqual(@as(?Ui.TerminalRequest, .copy), fx.ui.takeTerminalRequest());
    try fx.ui.copySystem(gpa, &fx.rt, false);
    try testing.expectEqual(@as(?Ui.TerminalRequest, .copy), fx.ui.takeTerminalRequest());
    try fx.ui.copySystem(gpa, &fx.rt, true); // a cut: a terminal's text cannot be cut
    try testing.expect(fx.ui.takeTerminalRequest() == null);
}
