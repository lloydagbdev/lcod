//! The table of a connection's channels: which children exist, and whether what crosses the seam on a channel
//! is allowed by the ordering rules of docs/design/services.md, section 4.5. Pure: no I/O, no allocation, no
//! clock. The host side asks it before it acts on a frame (`fromService`) and before it writes one
//! (`toService`); a service host can run the same table over what it is about to say. It does not decode,
//! route or own a child: it only remembers.
//!
//! The rules it enforces:
//! 1. `child_added` comes before any message on that channel, and a child's channel is greater than any
//!    earlier one of the connection (channels are never reused, and a table that only has to remember the
//!    largest stays small).
//! 2. The service says nothing on a child's channel until the host has said `hello` on it.
//! 3. `child_ended` is the last thing said about a channel; after it nothing crosses in either direction.
//! 4. Channel 0 is the service itself: always open, never announced, never ended.
//!
//! Nothing is promised across channels, so the table never compares two of them except for rule 1. A nonzero
//! channel that is not in the table is `Ended` if it is not greater than `highest` (it was announced once, so
//! it has ended) and `NotAnnounced` if it is: the table needs no memory of the ended.
const std = @import("std");
const message = @import("message.zig");

/// How many children a connection may have at once. The host answers the excess with `stop_child` (design
/// note, section 6).
pub const capacity = 256;

/// Why a message may not cross.
pub const Violation = error{
    /// `child_added` for channel 0.
    ChannelZero,
    /// `child_added` for a channel that is not greater than every earlier one.
    NotIncreasing,
    /// `child_added` when `capacity` children are open.
    TooMany,
    /// Something about a nonzero channel that was never announced (rule 1); or `child_changed` /
    /// `child_ended` for one.
    NotAnnounced,
    /// The service spoke on a channel the host has not said `hello` on (rule 2).
    NotGreeted,
    /// Something crossed on a channel after `child_ended` (rule 3).
    Ended,
};

const Entry = struct {
    channel: message.Channel,
    greeted: bool = false,
    /// The id of the next request the host sends on this channel: ids are per channel and never reused within
    /// one.
    next_id: message.Id = 1,
};

/// The table of one connection's channels: which children are open, which the host has greeted, and the next
/// request id of each. It is the rules of `docs/design/services.md` section 4.5 and nothing more.
pub const Channels = struct {
    entries: [capacity]Entry = undefined,
    len: usize = 0,
    /// The greatest channel ever announced on this connection, open or ended: 0 before the first.
    highest: message.Channel = 0,

    /// An empty table: channel 0 only, no children announced.
    pub const init: Channels = .{};

    /// The entry of an open child, or null. Linear: there are at most `capacity` and the table is otherwise
    /// idle.
    fn indexOf(self: *const Channels, channel: message.Channel) ?usize {
        for (self.entries[0..self.len], 0..) |e, i| {
            if (e.channel == channel) return i;
        }
        return null;
    }

    /// The entry of an open child, or the violation its absence means: it was announced and ended (`Ended`),
    /// or never was (`NotAnnounced`). Only after `highest` is written, so the two cases are told apart
    /// without remembering the ended.
    fn openIndex(self: *const Channels, channel: message.Channel) Violation!usize {
        if (self.indexOf(channel)) |i| return i;
        return if (channel <= self.highest) error.Ended else error.NotAnnounced;
    }

    /// The id for the next request the host sends on `channel`, which is then used up: 1, 2, ... for each
    /// child, in order. A child that is not open is refused as `toService` would (`NotAnnounced`, `Ended`).
    /// Channel 0 has no counter here: the host keeps that one, which goes on across restarts of the service;
    /// asking for it is `ChannelZero`.
    pub fn takeId(self: *Channels, channel: message.Channel) Violation!message.Id {
        if (channel == message.own_channel) return error.ChannelZero;
        const e = &self.entries[try self.openIndex(channel)];
        const id = e.next_id;
        e.next_id += 1;
        return id;
    }

    /// How many children are open.
    pub fn count(self: *const Channels) usize {
        return self.len;
    }

    /// Whether `channel` is a child that is announced and not ended. Channel 0 is not a child: false.
    pub fn isOpen(self: *const Channels, channel: message.Channel) bool {
        if (channel == message.own_channel) return false;
        return self.indexOf(channel) != null;
    }

    /// Whether the host has said `hello` on `channel`.
    pub fn isGreeted(self: *const Channels, channel: message.Channel) bool {
        const i = self.indexOf(channel) orelse return false;
        return self.entries[i].greeted;
    }

    /// Checks a message the service sent on `channel` and, if it is allowed, takes note of it.
    ///
    /// On channel 0: `child_added` announces a child (`ChannelZero`, `NotIncreasing`, `TooMany`);
    /// `child_changed` needs an open child (`NotAnnounced`, or `Ended` if it is one that has ended);
    /// `child_ended` closes an open child, the same errors, and after it the channel is `Ended` for good.
    /// Every other message on channel 0 is allowed. On a nonzero channel: any message needs the child open
    /// and greeted (`NotAnnounced`, `Ended`, `NotGreeted`). A message that is refused changes nothing.
    pub fn fromService(self: *Channels, channel: message.Channel, m: message.Message) Violation!void {
        if (channel != message.own_channel) {
            const i = try self.openIndex(channel);
            if (!self.entries[i].greeted) return error.NotGreeted;
            return;
        }
        // Channel 0 is the service itself: only the control-plane events about a child change the table.
        switch (m) {
            .event => |e| switch (e) {
                .child_added => |info| {
                    if (info.child == message.own_channel) return error.ChannelZero;
                    if (info.child <= self.highest) return error.NotIncreasing;
                    if (self.len == capacity) return error.TooMany;
                    self.entries[self.len] = .{ .channel = info.child };
                    self.len += 1;
                    self.highest = info.child;
                },
                .child_changed => |info| _ = try self.openIndex(info.child),
                .child_ended => |end| {
                    const i = try self.openIndex(end.child);
                    // Keep the table dense without an order: the last entry takes the place of the ended
                    // child.
                    self.entries[i] = self.entries[self.len - 1];
                    self.len -= 1;
                },
                else => {},
            },
            else => {},
        }
    }

    /// Checks a message the host is about to send on `channel` and, if it is allowed, takes note of it: a
    /// `hello` request on a child's channel greets it. Channel 0 is always allowed; a nonzero channel needs
    /// its child open (`NotAnnounced`, `Ended`). A message that is refused changes nothing.
    pub fn toService(self: *Channels, channel: message.Channel, m: message.Message) Violation!void {
        if (channel == message.own_channel) return;
        const i = try self.openIndex(channel);
        switch (m) {
            .request => |r| switch (r.body) {
                .hello => self.entries[i].greeted = true,
                else => {},
            },
            else => {},
        }
    }

    /// The connection ended: every child ends with it. Forgets the open children (the largest channel is
    /// kept: a table does not go back, even though no connection reuses it). Returns how many were open.
    pub fn endAll(self: *Channels) usize {
        const n = self.len;
        self.len = 0; // `highest` stays: the table does not go back
        return n;
    }
};

// ---- tests ----

const testing = std.testing;

fn added(child: message.Channel) message.Message {
    return .{ .event = .{ .child_added = .{ .child = child, .key = "k" } } };
}

fn changed(child: message.Channel) message.Message {
    return .{ .event = .{
        .child_changed = .{ .child = child, .key = "k", .state = .running, .generation = 1 },
    } };
}

fn ended(child: message.Channel) message.Message {
    return .{ .event = .{ .child_ended = .{ .child = child, .reason = .exited } } };
}

fn hello() message.Message {
    return .{ .request = .{ .id = 1, .body = .{ .hello = .{ .channels = true } } } };
}

const view: message.Message = .{ .request = .{ .id = 2, .body = .{ .view = .{} } } };
const done: message.Message = .{ .reply = .{ .id = 2, .result = .{ .ok = .done } } };

test "channel 0 is always open and says anything but a child's announcement" {
    var t: Channels = .init;
    try t.toService(0, hello());
    try t.fromService(0, .{ .reply = .{ .id = 1, .result = .{ .ok = .{ .hello = .{ .tool = "svc" } } } } });
    try t.fromService(0, .{ .event = .{ .title = .{ .title = "svc" } } });
    try testing.expectEqual(@as(usize, 0), t.count());
    try testing.expect(!t.isOpen(0)); // it is not a child
}

test "a child is announced, greeted, spoken on, and ended" {
    var t: Channels = .init;
    try t.fromService(0, added(3));
    try testing.expect(t.isOpen(3));
    try testing.expect(!t.isGreeted(3));
    try testing.expectEqual(@as(usize, 1), t.count());
    try t.toService(3, hello());
    try testing.expect(t.isGreeted(3));
    try t.fromService(3, .{ .reply = .{ .id = 1, .result = .{ .ok = .{ .hello = .{ .tool = "notes" } } } } });
    try t.fromService(3, done);
    try t.fromService(0, changed(3));
    try t.fromService(0, ended(3));
    try testing.expect(!t.isOpen(3));
    try testing.expectEqual(@as(usize, 0), t.count());
}

test "rule 1: nothing on a channel that was not announced" {
    var t: Channels = .init;
    try testing.expectError(error.NotAnnounced, t.fromService(5, done));
    try testing.expectError(error.NotAnnounced, t.toService(5, hello()));
    try testing.expectError(error.NotAnnounced, t.fromService(0, changed(5)));
    try testing.expectError(error.NotAnnounced, t.fromService(0, ended(5)));
}

test "rule 1: channels are announced in increasing order and never twice" {
    var t: Channels = .init;
    try testing.expectError(error.ChannelZero, t.fromService(0, added(0)));
    try t.fromService(0, added(4));
    try testing.expectError(error.NotIncreasing, t.fromService(0, added(4)));
    try testing.expectError(error.NotIncreasing, t.fromService(0, added(2)));
    try t.fromService(0, added(5));
    try t.fromService(0, ended(5));
    // an ended channel is not reused
    try testing.expectError(error.NotIncreasing, t.fromService(0, added(5)));
    try t.fromService(0, added(0xffff_ffff));
    try testing.expect(t.isOpen(4) and t.isOpen(0xffff_ffff));
}

test "rule 2: the service says nothing on a channel the host has not greeted" {
    var t: Channels = .init;
    try t.fromService(0, added(1));
    try testing.expectError(error.NotGreeted, t.fromService(1, done));
    try testing.expect(!t.isGreeted(1)); // a refusal changes nothing
    try t.toService(1, view); // the host may speak first on it, without hello: only a hello greets
    try testing.expect(!t.isGreeted(1));
    try testing.expectError(error.NotGreeted, t.fromService(1, done));
    try t.toService(1, hello());
    try t.fromService(1, done);
}

test "rule 3: after child_ended nothing crosses, either way, and the ending is said once" {
    var t: Channels = .init;
    try t.fromService(0, added(2));
    try t.toService(2, hello());
    try t.fromService(0, ended(2));
    try testing.expectError(error.Ended, t.fromService(2, done));
    try testing.expectError(error.Ended, t.toService(2, view));
    try testing.expectError(error.Ended, t.fromService(0, changed(2)));
    try testing.expectError(error.Ended, t.fromService(0, ended(2)));
}

test "a refused message changes nothing" {
    var t: Channels = .init;
    try t.fromService(0, added(3));
    try testing.expectError(error.NotIncreasing, t.fromService(0, added(3)));
    try testing.expectEqual(@as(usize, 1), t.count());
    try testing.expect(t.isOpen(3));
    try testing.expectError(error.NotAnnounced, t.fromService(0, ended(9)));
    try testing.expectEqual(@as(usize, 1), t.count());
}

test "capacity: the table refuses the child that does not fit, and takes one again when one ends" {
    var t: Channels = .init;
    var c: message.Channel = 1;
    while (c <= capacity) : (c += 1) try t.fromService(0, added(c));
    try testing.expectEqual(@as(usize, capacity), t.count());
    try testing.expectError(error.TooMany, t.fromService(0, added(capacity + 1)));
    try t.fromService(0, ended(7));
    try t.fromService(0, added(capacity + 1));
    try testing.expectEqual(@as(usize, capacity), t.count());
    try testing.expect(t.isOpen(8) and t.isOpen(capacity + 1) and !t.isOpen(7));
}

test "the connection ending ends every child, and the table does not go back" {
    var t: Channels = .init;
    try t.fromService(0, added(1));
    try t.fromService(0, added(2));
    try t.fromService(0, ended(1));
    try testing.expectEqual(@as(usize, 1), t.endAll());
    try testing.expectEqual(@as(usize, 0), t.count());
    try testing.expect(!t.isOpen(2));
    try testing.expectEqual(@as(usize, 0), t.endAll());
    try testing.expectError(error.NotIncreasing, t.fromService(0, added(2)));
}

test "request ids are per channel, start at 1, and are not shared" {
    var t: Channels = .init;
    try t.fromService(0, added(1));
    try t.fromService(0, added(2));
    try testing.expectEqual(@as(message.Id, 1), try t.takeId(1));
    try testing.expectEqual(@as(message.Id, 2), try t.takeId(1));
    try testing.expectEqual(@as(message.Id, 1), try t.takeId(2));
    try testing.expectError(error.ChannelZero, t.takeId(0));
    try testing.expectError(error.NotAnnounced, t.takeId(3));
    try t.fromService(0, ended(2));
    try testing.expectError(error.Ended, t.takeId(2));
    try testing.expectEqual(@as(message.Id, 3), try t.takeId(1));
}
