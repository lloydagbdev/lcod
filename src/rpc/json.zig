//! rpc/json: small helpers over `std.json.Value` for reading protocol messages: a field by name, and typed reads.
const std = @import("std");

// ----------------------------------------------------------------- JSON

pub const Value = std.json.Value;

/// An empty JSON object (a bare `.{}` prints as an empty array).
pub const Empty = struct {};
pub const empty: Empty = .{};

/// `v.object.get(key)` that tolerates a non-object.
pub fn get(v: Value, key: []const u8) ?Value {
    if (v != .object) return null;
    return v.object.get(key);
}

pub fn getString(v: Value, key: []const u8) ?[]const u8 {
    const x = get(v, key) orelse return null;
    return if (x == .string) x.string else null;
}

pub fn getInt(v: Value, key: []const u8) ?i64 {
    const x = get(v, key) orelse return null;
    return if (x == .integer) x.integer else null;
}
