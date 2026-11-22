//! A small task queue: ordinary Zig that uses a good part of the language.
//! It is written for the syntax corpus and is not meant to be built.
const std = @import("std");
const Allocator = std.mem.Allocator;

const MAX_TASKS: usize = 1_024;
const VERSION_MAJOR = 2;
const PI: f64 = 3.141_592_65;
const MASK: u8 = 0b1010_1010;
const FLAGS: u16 = 0xbeef;
const MILLION: u32 = 1_000_000;
const TINY: f64 = 1.5e-9;
const NONE: ?*const anyopaque = null;

/// How urgent a task is.
pub const Priority = enum(u8) {
    low = 0,
    normal = 1,
    high = 2,
    urgent = 255,

    pub fn label(self: Priority) []const u8 {
        return switch (self) {
            .low => "low",
            .normal => "normal",
            .high => "high",
            .urgent => "urgent",
        };
    }
};

/// A unit of work, with an optional owner.
pub const Task = struct {
    id: u64,
    title: []const u8,
    priority: Priority = .normal,
    done: bool = false,
    owner: ?[]const u8 = null,

    pub fn isOpen(self: Task) bool {
        return !self.done;
    }

    pub fn describe(self: Task, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "#{d} {s} ({s})", .{
            self.id,
            self.title,
            self.priority.label(),
        });
    }
};

pub const QueueError = error{
    Full,
    Empty,
    OutOfMemory,
};

pub const Queue = struct {
    items: std.ArrayList(Task) = .empty,
    next_id: u64 = 1,
    name: []const u8,

    pub fn init(name: []const u8) Queue {
        return .{ .name = name };
    }

    pub fn deinit(self: *Queue, gpa: Allocator) void {
        self.items.deinit(gpa);
    }

    pub fn push(self: *Queue, gpa: Allocator, title: []const u8, priority: Priority) QueueError!u64 {
        if (self.items.items.len >= MAX_TASKS) return error.Full;
        const id = self.next_id;
        self.next_id +%= 1;
        self.items.append(gpa, .{
            .id = id,
            .title = title,
            .priority = priority,
        }) catch return error.OutOfMemory;
        return id;
    }

    pub fn pop(self: *Queue) QueueError!Task {
        if (self.items.items.len == 0) return error.Empty;
        return self.items.orderedRemove(0);
    }

    pub fn countOpen(self: Queue) usize {
        var n: usize = 0;
        for (self.items.items) |task| {
            if (task.isOpen()) n += 1;
        }
        return n;
    }
};

fn comparePriority(_: void, a: Task, b: Task) bool {
    return @backingInt(a.priority) > @backingInt(b.priority);
}

pub fn main() !void {
    var gpa_state = std.heap.GeneralPurposeAllocator(.{}){};
    defer _ = gpa_state.deinit();
    const gpa = gpa_state.allocator();

    var queue = Queue.init("inbox");
    defer queue.deinit(gpa);

    const urgent = try queue.push(gpa, "fix the \"urgent\" bug\n", .urgent);
    _ = try queue.push(gpa, "write docs\ttabs and \x41 escapes", .low);
    _ = try queue.push(gpa, "ship it", .high);

    std.mem.sort(Task, queue.items.items, {}, comparePriority);
    while (queue.pop()) |task| {
        if (task.id == urgent) continue;
        std.debug.print("{d}: {s}\n", .{ task.id, task.title });
    } else |err| switch (err) {
        error.Empty => std.debug.print("empty queue: {s}\n", .{queue.name}),
        else => return err,
    }

    const message =
        \\A multi-line string keeps
        \\its newlines and "quotes".
    ;
    if (message.len > 0 and queue.countOpen() == 0) {
        std.debug.print("v{d} {s}\n", .{ VERSION_MAJOR, message });
    }
}
