//! MCP "roots": the client's own list of the project directories it works in. A client that declares the `roots` capability can be asked for them (`roots/list`), which is how
//! an MCP server learns which project it is for when the client starts it somewhere else (OpenCode starts every server in /tmp). The editor for a project is then found by those
//! directories instead of by the server's working directory.
const std = @import("std");

/// The request the server sends to the client. `id` is a string no request of the client's can be.
pub fn request(gpa: std.mem.Allocator, id: []const u8) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"roots/list\"}}", .{id});
}

pub const Error = error{BadRoots} || std.mem.Allocator.Error;

const Response = struct {
    id: ?std.json.Value = null,
    result: ?struct { roots: ?[]const struct { uri: ?[]const u8 = null } = null } = null,
    @"error": ?std.json.Value = null,
};

/// Reads a line as the answer to the request with `id`. Null when the line is something else (a request or notification of the client, to be handled as usual); an error when it
/// is the answer and is no list of roots. The paths are the `file:` roots, owned by the caller; roots of another kind are left out.
pub fn parseResponse(gpa: std.mem.Allocator, line: []const u8, id: []const u8) Error!?[][]u8 {
    var parsed = std.json.parseFromSlice(Response, gpa, line, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer parsed.deinit();
    const got_id = parsed.value.id orelse return null;
    switch (got_id) {
        .string => |s| if (!std.mem.eql(u8, s, id)) return null,
        else => return null,
    }
    if (parsed.value.@"error" != null) return error.BadRoots;
    const result = parsed.value.result orelse return error.BadRoots;
    const roots = result.roots orelse return error.BadRoots;
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| gpa.free(p);
        out.deinit(gpa);
    }
    for (roots) |r| {
        const uri = r.uri orelse continue;
        if (try fileUriToPath(gpa, uri)) |path| try out.append(gpa, path);
    }
    return try out.toOwnedSlice(gpa);
}

/// The path of a `file:` URI (`file:///home/a%20b` is `/home/a b`; a host of `localhost` or none is this machine), or null for anything else.
pub fn fileUriToPath(gpa: std.mem.Allocator, uri: []const u8) std.mem.Allocator.Error!?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    if (std.mem.startsWith(u8, rest, "localhost/")) rest = rest["localhost".len..];
    if (rest.len == 0 or rest[0] != '/') return null; // a host that is not this one
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (rest[i] == '%' and i + 2 < rest.len) {
            const byte = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch {
                try out.append(gpa, rest[i]);
                continue;
            };
            try out.append(gpa, byte);
            i += 2;
        } else try out.append(gpa, rest[i]);
    }
    // a trailing slash is the same directory
    while (out.items.len > 1 and out.items[out.items.len - 1] == '/') _ = out.pop();
    return try out.toOwnedSlice(gpa);
}

// ---- tests ----

const testing = std.testing;

test "a file URI is a path: percent escapes decoded, localhost allowed, other hosts and other schemes not" {
    const gpa = testing.allocator;
    const a = (try fileUriToPath(gpa, "file:///home/lloyd/proj")).?;
    defer gpa.free(a);
    try testing.expectEqualStrings("/home/lloyd/proj", a);
    const b = (try fileUriToPath(gpa, "file:///home/a%20b/c%C3%A9/")).?;
    defer gpa.free(b);
    try testing.expectEqualStrings("/home/a b/cé", b);
    const c = (try fileUriToPath(gpa, "file://localhost/x/y")).?;
    defer gpa.free(c);
    try testing.expectEqualStrings("/x/y", c);
    const root = (try fileUriToPath(gpa, "file:///")).?;
    defer gpa.free(root);
    try testing.expectEqualStrings("/", root);
    try testing.expect((try fileUriToPath(gpa, "file://other-host/x")) == null);
    try testing.expect((try fileUriToPath(gpa, "https://example.com/x")) == null);
    try testing.expect((try fileUriToPath(gpa, "")) == null);
    // a damaged escape is kept as it is, not a panic
    const d = (try fileUriToPath(gpa, "file:///a%zz%4")).?;
    defer gpa.free(d);
    try testing.expectEqualStrings("/a%zz%4", d);
}

test "the client's answer to roots/list is read only when it is the answer to ours" {
    const gpa = testing.allocator;
    const ok = (try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"r1\",\"result\":{\"roots\":[{\"uri\":\"file:///work/one\",\"name\":\"one\"},{\"uri\":\"https://x/y\"},{\"uri\":\"file:///work/two\"}]}}", "r1")).?;
    defer {
        for (ok) |p| gpa.free(p);
        gpa.free(ok);
    }
    try testing.expectEqual(@as(usize, 2), ok.len); // the one that is not a file is left out
    try testing.expectEqualStrings("/work/one", ok[0]);
    try testing.expectEqualStrings("/work/two", ok[1]);

    // other lines are not the answer: a request, a notification, another id, a number id, not JSON
    try testing.expect((try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{}}", "r1")) == null);
    try testing.expect((try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\"}", "r1")) == null);
    try testing.expect((try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"r2\",\"result\":{\"roots\":[]}}", "r1")) == null);
    try testing.expect((try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"roots\":[]}}", "r1")) == null);
    try testing.expect((try parseResponse(gpa, "not json", "r1")) == null);

    // the answer, and no list: an error from the client, or a result that is not roots
    try testing.expectError(error.BadRoots, parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"r1\",\"error\":{\"code\":-32601,\"message\":\"no\"}}", "r1"));
    try testing.expectError(error.BadRoots, parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"r1\",\"result\":{}}", "r1"));
    const none = (try parseResponse(gpa, "{\"jsonrpc\":\"2.0\",\"id\":\"r1\",\"result\":{\"roots\":[]}}", "r1")).?;
    defer gpa.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "the request names roots/list and carries our id" {
    const r = try request(testing.allocator, "fugon-roots-1");
    defer testing.allocator.free(r);
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"fugon-roots-1\",\"method\":\"roots/list\"}", r);
}
