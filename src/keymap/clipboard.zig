//! The clipboard as the hosts provide it. The core decides what goes on it (`Runtime.copyText`, `Runtime.cut`) and how a
//! paste is spread over carets (`Command.paste`); where it lives is the host's: the window's system clipboard on the
//! desktop, the terminal's (through OSC 52, which can only be written) and an editor register in the terminal.
//!
//! A host fills one in and gives it to the `Ui`. `Memory` is the plain version: a register in the process, which is also the
//! fallback of a host that cannot read the system clipboard.
const std = @import("std");

pub const Clipboard = struct {
    ctx: ?*anyopaque = null,
    /// A copy of the text on the clipboard, which the caller frees; null when it is empty or cannot be read.
    getFn: ?*const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator) ?[]u8 = null,
    setFn: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// Writes the system clipboard, for a host whose ordinary clipboard is not it (the terminal's is an editor register).
    /// Null when the ordinary one already is, or there is no way to.
    setSystemFn: ?*const fn (ctx: ?*anyopaque, text: []const u8) void = null,
    /// Asks the system clipboard to be sent, for a host that can only ask and be answered later (a terminal: the reply
    /// comes as an event, which the host passes to `Ui.pasted`). False when it cannot ask. Null when the ordinary
    /// clipboard already is the system's.
    requestSystemFn: ?*const fn (ctx: ?*anyopaque) bool = null,

    pub fn get(c: Clipboard, gpa: std.mem.Allocator) ?[]u8 {
        const f = c.getFn orelse return null;
        return f(c.ctx, gpa);
    }

    /// Whether the system clipboard is its own thing here, written and asked for separately.
    pub fn hasSystem(c: Clipboard) bool {
        return c.setSystemFn != null;
    }

    pub fn setSystem(c: Clipboard, text: []const u8) bool {
        const f = c.setSystemFn orelse return false;
        f(c.ctx, text);
        return true;
    }

    /// True if the request went out; the answer arrives later.
    pub fn requestSystem(c: Clipboard) bool {
        const f = c.requestSystemFn orelse return false;
        return f(c.ctx);
    }

    /// False when there is nowhere to put it.
    pub fn set(c: Clipboard, text: []const u8) bool {
        const f = c.setFn orelse return false;
        f(c.ctx, text);
        return true;
    }
};

/// A clipboard that is a register in the process.
pub const Memory = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) Memory {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Memory) void {
        m.text.deinit(m.gpa);
    }

    pub fn clipboard(m: *Memory) Clipboard {
        return .{ .ctx = m, .getFn = get, .setFn = set };
    }

    pub fn put(m: *Memory, text: []const u8) void {
        m.text.clearRetainingCapacity();
        m.text.appendSlice(m.gpa, text) catch m.text.clearRetainingCapacity(); // out of memory: an empty clipboard, not half a copy
    }

    pub fn copyOut(m: *const Memory, gpa: std.mem.Allocator) ?[]u8 {
        if (m.text.items.len == 0) return null;
        return gpa.dupe(u8, m.text.items) catch null;
    }

    fn get(ctx: ?*anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const m: *Memory = @ptrCast(@alignCast(ctx.?));
        return m.copyOut(gpa);
    }

    fn set(ctx: ?*anyopaque, text: []const u8) void {
        const m: *Memory = @ptrCast(@alignCast(ctx.?));
        m.put(text);
    }
};

test "a memory clipboard keeps the last text, and an empty one reads as nothing" {
    const gpa = std.testing.allocator;
    var m = Memory.init(gpa);
    defer m.deinit();
    const c = m.clipboard();
    try std.testing.expectEqual(@as(?[]u8, null), c.get(gpa));
    try std.testing.expect(c.set("héllo"));
    const got = c.get(gpa).?;
    defer gpa.free(got);
    try std.testing.expectEqualStrings("héllo", got);
    try std.testing.expect(!(Clipboard{}).set("x")); // no backend
}
