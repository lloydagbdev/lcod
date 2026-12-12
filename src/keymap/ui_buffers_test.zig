//! The `Alt+B` mode: its keys, and closing several buffers, which asks about each unsaved one (`guards.zig`).
const std = @import("std");
const editor = @import("editor");
const Ui = @import("ui.zig").Ui;

const testing = std.testing;
const gpa = testing.allocator;

/// Three buffers in the order they were opened; the last one is current.
const Fixture = struct {
    rt: editor.Runtime,
    ui: Ui = .{},

    fn init(f: *Fixture) !void {
        f.* = .{ .rt = try editor.Runtime.init(gpa, testing.io, ".", "one", "") };
        try f.rt.run(.{ .buffer = .new });
        try f.rt.run(.{ .buffer = .new });
    }

    fn deinit(f: *Fixture) void {
        f.ui.deinit(gpa);
        f.rt.deinit();
    }

    /// `Alt+B` and then `letter`.
    fn mode(f: *Fixture, letter: u8) !void {
        try f.ui.bufferModeBegin(gpa);
        try testing.expect(try f.ui.paneKey(gpa, &f.rt, .{ .letter = letter }));
    }

    fn type_(f: *Fixture, text: []const u8) !void {
        try f.rt.run(.{ .insert = text });
    }

    fn ids(f: *Fixture, out: *[8]editor.BufferId) ![]editor.BufferId {
        const infos = try f.rt.buffers(gpa);
        defer gpa.free(infos);
        for (infos, 0..) |info, i| out[i] = info.id;
        return out[0..infos.len];
    }

    fn current(f: *Fixture) !editor.BufferId {
        const infos = try f.rt.buffers(gpa);
        defer gpa.free(infos);
        for (infos) |info| if (info.current) return info.id;
        unreachable;
    }

    fn answer(f: *Fixture, letter: []const u8) !void {
        _ = try f.ui.modalKey(gpa, &f.rt, .{ .text = letter });
    }
};

test "Alt+B lists its keys, takes one and ends; n and p step and the mode stays" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var buf: [8]editor.BufferId = undefined;
    const before = try f.ids(&buf);
    const last = before[2];

    try f.ui.bufferModeBegin(gpa);
    try testing.expect(f.ui.paneModal());
    const ov = (try f.ui.overlay(arena.allocator(), &f.rt)).?;
    try testing.expectEqualStrings(" Alt+B", ov.header);
    try testing.expect(ov.rows.len > 5);

    _ = try f.ui.paneKey(gpa, &f.rt, .{ .letter = 'n' });
    try testing.expect(f.ui.paneModal() and try f.current() != last);
    _ = try f.ui.paneKey(gpa, &f.rt, .{ .letter = 'p' });
    try testing.expect(try f.current() == last);
    _ = try f.ui.paneKey(gpa, &f.rt, .escape);
    try testing.expect(!f.ui.paneModal());

    try f.mode('d'); // close the current one
    try testing.expect(!f.ui.paneModal());
    var after: [8]editor.BufferId = undefined;
    try testing.expectEqual(2, (try f.ids(&after)).len);
}

test "close others keeps the current buffer; close all leaves one empty buffer" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const keep = try f.current();
    var buf: [8]editor.BufferId = undefined;
    try f.mode('o');
    try testing.expectEqualSlices(editor.BufferId, &.{keep}, try f.ids(&buf));
    try f.mode('a');
    const left = try f.ids(&buf);
    try testing.expectEqual(1, left.len);
    try testing.expect(left[0] != keep);
}

test "close all asks about each unsaved buffer; d discards and goes on" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var buf: [8]editor.BufferId = undefined;
    const all = try f.ids(&buf);
    const first = all[0];
    const third = all[2];
    try f.type_("x"); // the third
    try f.rt.run(.{ .buffer = .{ .switch_to = first } });
    try f.type_("y");

    try f.mode('a');
    try testing.expectEqual(first, f.ui.question.?.buffer);
    try f.answer("d");
    try testing.expectEqual(third, f.ui.question.?.buffer); // the clean one between them went without a question
    try f.answer("d");
    try testing.expect(f.ui.question == null);
    var after: [8]editor.BufferId = undefined;
    try testing.expectEqual(1, (try f.ids(&after)).len);
}

test "Esc at a question stops closing, and a later close does not resume it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var buf: [8]editor.BufferId = undefined;
    const all = try f.ids(&buf);
    const first = all[0];
    const second = all[1];
    const third = all[2];
    try f.rt.run(.{ .buffer = .{ .switch_to = second } });
    try f.type_("y");

    try f.mode('a'); // closes the first, stops at the second
    try testing.expectEqual(second, f.ui.question.?.buffer);
    _ = try f.ui.modalKey(gpa, &f.rt, .escape);
    var after: [8]editor.BufferId = undefined;
    try testing.expectEqualSlices(editor.BufferId, &.{ second, third }, try f.ids(&after));
    try testing.expect(first != second);

    try f.mode('d'); // the second alone: asks, discards, and nothing else follows
    try f.answer("d");
    try testing.expectEqualSlices(editor.BufferId, &.{third}, try f.ids(&after));
}

test "close saved leaves the unsaved buffers" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dirty = try f.current();
    try f.type_("x");
    try f.mode('u');
    try testing.expect(f.ui.question == null);
    var buf: [8]editor.BufferId = undefined;
    try testing.expectEqualSlices(editor.BufferId, &.{dirty}, try f.ids(&buf));
}

test "s on a buffer with no file does what the leader's save does" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.type_("x");
    try f.ui.runBinding(gpa, &f.rt, .{ .editor = "file.save" });
    const prompt = f.ui.prompt.open;
    const message = try gpa.dupe(u8, f.ui.message.items);
    defer gpa.free(message);
    f.ui.prompt.hide(gpa);
    f.ui.message.clearRetainingCapacity();
    try f.mode('s');
    try testing.expectEqual(prompt, f.ui.prompt.open);
    try testing.expectEqualStrings(message, f.ui.message.items);
}
