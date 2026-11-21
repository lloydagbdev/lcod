//! Reading the payload of an op, and writing text into an answer. The same rules as `src/tui/embed_core.zig`'s private reader (a payload is one MessagePack map, a key an op
//! does not know is skipped, anything else is `BadPayload`); it is copied here because the listener must not import a host. Where the two meet again, one of them goes.
const std = @import("std");
const protocol = @import("protocol");

pub const mp = protocol.msgpack;

pub const Error = error{BadPayload} || std.mem.Allocator.Error || mp.WriteError;

/// The most pairs one payload may hold. Every op reads a handful of keys and a later version may add some; each pair costs at least two bytes, so a map of more pairs than
/// the bytes can hold is nonsense, and a bound keeps a hostile map from being walked.
pub const max_payload_fields: usize = 16;

/// One MessagePack map, read pair by pair: an op asks for each key with `key`, then reads its value with `str`, `uint` or `skipValue`.
pub const Payload = struct {
    cur: mp.Cursor,
    left: usize,
    /// A key was read and its value has not been yet: asking for another key now would read a value as a key.
    pending: bool = false,

    pub fn init(bytes: []const u8) Error!Payload {
        var cur = mp.Cursor.init(bytes);
        const n = cur.readMapLen() catch |e| return decodeError(e);
        if (n > max_payload_fields) return error.BadPayload;
        // the shortest key and the shortest value are one byte each: a map of n pairs is never shorter than 2n bytes
        if (n > cur.remaining() / 2) return error.BadPayload;
        return .{ .cur = cur, .left = n };
    }

    /// The next key, or null when the map is done (its value follows).
    pub fn key(p: *Payload) Error!?[]const u8 {
        if (p.pending) return error.BadPayload;
        if (p.left == 0) return null;
        p.left -= 1;
        const k = p.cur.readStr() catch |e| return decodeError(e);
        p.pending = true;
        return k;
    }

    pub fn str(p: *Payload) Error![]const u8 {
        if (!p.pending) return error.BadPayload;
        const v = p.cur.readStr() catch |e| return decodeError(e);
        p.pending = false;
        return v;
    }

    pub fn uint(p: *Payload) Error!u64 {
        if (!p.pending) return error.BadPayload;
        const v = p.cur.readUint() catch |e| return decodeError(e);
        p.pending = false;
        return v;
    }

    pub fn skipValue(p: *Payload) Error!void {
        if (!p.pending) return error.BadPayload;
        p.cur.skip() catch |e| return decodeError(e);
        p.pending = false;
    }

    /// The length of the array whose value follows the current key. Each element takes at least one byte, so a length the bytes that are left cannot hold is a payload
    /// that lies: it is refused here rather than walked.
    pub fn arrayLen(p: *Payload) Error!usize {
        if (!p.pending) return error.BadPayload;
        const n = p.cur.readArrayLen() catch |e| return decodeError(e);
        p.pending = false;
        if (n > p.cur.remaining()) return error.BadPayload;
        return n;
    }

    /// The map that follows (an element of an array, such as one edit of a proposal), read pair by pair with `Map`.
    pub fn mapValue(p: *Payload) Error!Map {
        if (p.pending) return error.BadPayload;
        const n = p.cur.readMapLen() catch |e| return decodeError(e);
        if (n > max_payload_fields) return error.BadPayload;
        // the shortest key and the shortest value are one byte each: a map of n pairs is never shorter than 2n bytes
        if (n > p.cur.remaining() / 2) return error.BadPayload;
        return .{ .cur = &p.cur, .left = n };
    }

    /// Nothing after the map: no pair left unread and no byte after it.
    pub fn finish(p: *Payload) Error!void {
        if (p.pending or p.left != 0 or p.cur.remaining() != 0) return error.BadPayload;
    }
};

/// A map nested in a payload (one element of an array): the same rules as `Payload`, with no allocation and the map's own pairs left to read. Its cursor is the payload's,
/// so the outer map goes on where this one ends.
pub const Map = struct {
    cur: *mp.Cursor,
    left: usize,
    /// A key was read and its value has not been yet.
    pending: bool = false,

    /// The next key, or null when the map is done (its value follows).
    pub fn key(m: *Map) Error!?[]const u8 {
        if (m.pending) return error.BadPayload;
        if (m.left == 0) return null;
        m.left -= 1;
        const k = m.cur.readStr() catch |e| return decodeError(e);
        m.pending = true;
        return k;
    }

    pub fn str(m: *Map) Error![]const u8 {
        if (!m.pending) return error.BadPayload;
        const v = m.cur.readStr() catch |e| return decodeError(e);
        m.pending = false;
        return v;
    }

    pub fn uint(m: *Map) Error!u64 {
        if (!m.pending) return error.BadPayload;
        const v = m.cur.readUint() catch |e| return decodeError(e);
        m.pending = false;
        return v;
    }

    pub fn skipValue(m: *Map) Error!void {
        if (!m.pending) return error.BadPayload;
        m.cur.skip() catch |e| return decodeError(e);
        m.pending = false;
    }

    /// Nothing left of this map: no pair unread and no value owed.
    pub fn finish(m: *Map) Error!void {
        if (m.pending or m.left != 0) return error.BadPayload;
    }
};

/// Reads a map whose keys an op does not use (they are skipped), such as the empty map of `workspace`.
pub fn skipAll(p: *Payload) Error!void {
    while (try p.key()) |_| try p.skipValue();
    try p.finish();
}

/// Every read that fails is a payload the op cannot read, except running out of memory.
pub fn decodeError(e: mp.Error) Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadPayload,
    };
}

/// A payload number as an index: one too large for this machine is past any text, which the answers clamp.
pub fn offsetOf(v: u64) usize {
    return std.math.cast(usize, v) orelse std.math.maxInt(usize);
}

/// Writes `s` as a MessagePack `str`, which must be UTF-8: each byte that is not part of a valid sequence becomes U+FFFD, one per byte (the editor's text may be any bytes; the
/// wire format's text cannot say so). Returns whether anything was replaced, so an answer can tell its reader that the text is not the buffer's bytes.
pub fn writeLossy(gpa: std.mem.Allocator, out: *mp.Writer, s: []const u8) Error!bool {
    if (std.unicode.utf8ValidateSlice(s)) {
        try out.str(s);
        return false;
    }
    var clean: std.ArrayList(u8) = .empty;
    defer clean.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        if (i + n > s.len) {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        }
        _ = std.unicode.utf8Decode(s[i..][0..n]) catch {
            try clean.appendSlice(gpa, "\xef\xbf\xbd");
            i += 1;
            continue;
        };
        try clean.appendSlice(gpa, s[i .. i + n]);
        i += n;
    }
    try out.str(clean.items);
    return true;
}
