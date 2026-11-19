//! Requests whose answer is edits to documents (formatting): the request, and the answers in the shapes servers send them. These tests are the specification;
//! the implementation is in `session.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

fn ready() !Session {
    var s = Session.init(testing.allocator);
    errdefer s.deinit();
    try s.begin("file:///proj");
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"positionEncoding\":\"utf-8\"}}}");
    while (s.takeOutgoing()) |b| testing.allocator.free(b);
    return s;
}

fn expectSent(s: *Session, contains: []const []const u8) !void {
    const body = s.takeOutgoing() orelse return error.NothingSent;
    defer testing.allocator.free(body);
    for (contains) |c| {
        if (std.mem.indexOf(u8, body, c) == null) {
            std.debug.print("message: {s}\nshould contain: {s}\n", .{ body, c });
            return error.WrongMessage;
        }
    }
}

fn reply(s: *Session, id: i64, result_json: []const u8) !void {
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result_json });
    defer testing.allocator.free(body);
    try s.receive(body);
}

test "a formatting request names the document and the options" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestFormatting("file:///proj/a.zig", 4, true);
    try expectSent(&s, &.{ "\"method\":\"textDocument/formatting\"", "\"uri\":\"file:///proj/a.zig\"", "\"tabSize\":4", "\"insertSpaces\":true" });
    const id2 = try s.requestFormatting("file:///proj/b.zig", 8, false);
    try testing.expect(id2 != id);
    try expectSent(&s, &.{ "\"tabSize\":8", "\"insertSpaces\":false" });
}

test "the answer is the edits for the document asked about, in the order sent" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestFormatting("file:///proj/a.zig", 4, true);
    try testing.expect(s.takeEdits(id) == null); // not come yet
    try reply(&s, id, "[{\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":5}},\"newText\":\"x\"}," ++
        "{\"range\":{\"start\":{\"line\":3,\"character\":0},\"end\":{\"line\":4,\"character\":1}},\"newText\":\"\"}]");
    var r = s.takeEdits(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.message.len);
    try testing.expectEqual(@as(usize, 1), r.files.len);
    try testing.expectEqualStrings("file:///proj/a.zig", r.files[0].uri);
    try testing.expectEqual(@as(usize, 2), r.files[0].edits.len);
    const e = r.files[0].edits[0];
    try testing.expectEqual(@as(usize, 1), e.start_line);
    try testing.expectEqual(@as(usize, 2), e.start_col);
    try testing.expectEqual(@as(usize, 1), e.end_line);
    try testing.expectEqual(@as(usize, 5), e.end_col);
    try testing.expectEqualStrings("x", e.new_text);
    try testing.expectEqual(@as(usize, 4), r.files[0].edits[1].end_line);
    try testing.expect(s.takeEdits(id) == null); // taken
}

test "null, an empty list and an error are answers with no edits; an error carries its message" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestFormatting("file:///proj/a.zig", 4, true);
    const b = try s.requestFormatting("file:///proj/a.zig", 4, true);
    const c = try s.requestFormatting("file:///proj/a.zig", 4, true);
    try reply(&s, a, "null");
    try reply(&s, b, "[]");
    const err = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"formatting is not supported\"}}}}", .{c});
    defer testing.allocator.free(err);
    try s.receive(err);
    var ra = s.takeEdits(a) orelse return error.NoAnswer;
    defer ra.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ra.files.len);
    try testing.expectEqual(@as(usize, 0), ra.message.len);
    var rb = s.takeEdits(b) orelse return error.NoAnswer;
    defer rb.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), rb.files.len);
    var rc = s.takeEdits(c) orelse return error.NoAnswer;
    defer rc.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), rc.files.len);
    try testing.expectEqualStrings("formatting is not supported", rc.message);
}

test "entries that are not edits are skipped, and a result of the wrong type is no edits" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestFormatting("file:///proj/a.zig", 4, true);
    const b = try s.requestFormatting("file:///proj/a.zig", 4, true);
    try reply(&s, a, "[1,{\"newText\":\"no range\"},{\"range\":{\"start\":{\"line\":0,\"character\":0}},\"newText\":\"no end\"}," ++
        "{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}}," ++
        "{\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":1}},\"newText\":\"ok\"}]");
    try reply(&s, b, "\"what\"");
    var ra = s.takeEdits(a) orelse return error.NoAnswer;
    defer ra.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), ra.files.len);
    try testing.expectEqual(@as(usize, 1), ra.files[0].edits.len);
    try testing.expectEqualStrings("ok", ra.files[0].edits[0].new_text);
    var rb = s.takeEdits(b) orelse return error.NoAnswer;
    defer rb.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), rb.files.len);
}

test "a cancelled request's answer is ignored, whether it comes later or has come already; an unknown id is ignored" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestFormatting("file:///proj/a.zig", 4, true);
    s.cancelEdits(a);
    try reply(&s, a, "[]");
    try testing.expect(s.takeEdits(a) == null);
    const b = try s.requestFormatting("file:///proj/a.zig", 4, true);
    try reply(&s, b, "[]");
    s.cancelEdits(b); // frees the stored answer (the testing allocator checks)
    try testing.expect(s.takeEdits(b) == null);
    s.cancelEdits(9999);
    try reply(&s, 9999, "[]");
}

test "pending and stored edit requests are freed with the session" {
    var s = try ready();
    _ = try s.requestFormatting("file:///proj/a.zig", 4, true);
    const b = try s.requestFormatting("file:///proj/b.zig", 4, true);
    try reply(&s, b, "[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"z\"}]");
    s.deinit();
}

test "a references request names the document and the position, and its answer is a list of places like a definition's" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestReferences("file:///proj/a.zig", 3, 7);
    try expectSent(&s, &.{ "\"method\":\"textDocument/references\"", "\"uri\":\"file:///proj/a.zig\"", "\"line\":3", "\"character\":7", "\"includeDeclaration\":true" });
    try reply(&s, id, "[{\"uri\":\"file:///proj/a.zig\",\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":5}}}," ++
        "{\"uri\":\"file:///proj/b.zig\",\"range\":{\"start\":{\"line\":9,\"character\":0},\"end\":{\"line\":9,\"character\":3}}}]");
    var d = s.takeDefinition(id) orelse return error.NoAnswer;
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), d.places.len);
    try testing.expectEqualStrings("file:///proj/a.zig", d.places[0].uri);
    try testing.expectEqual(@as(usize, 1), d.places[0].line);
    try testing.expectEqual(@as(usize, 2), d.places[0].col);
    try testing.expectEqualStrings("file:///proj/b.zig", d.places[1].uri);
    try testing.expectEqual(@as(usize, 9), d.places[1].line);
}

test "a references request can be cancelled like a definition, and null is no places" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestReferences("file:///proj/a.zig", 0, 0);
    const b = try s.requestReferences("file:///proj/a.zig", 0, 0);
    s.cancelDefinition(a);
    try reply(&s, a, "[]");
    try testing.expect(s.takeDefinition(a) == null);
    try reply(&s, b, "null");
    var d = s.takeDefinition(b) orelse return error.NoAnswer;
    defer d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), d.places.len);
}
