//! The completion part of the language-server session: the request, and the answer in all the shapes servers send it. These tests are
//! the specification; the implementation is in `session.zig`.
const std = @import("std");
const session = @import("session.zig");
const Session = session.Session;

const testing = std.testing;

/// A session that has finished its handshake, with what it queued (initialize, initialized) thrown away.
fn ready() !Session {
    var s = Session.init(testing.allocator);
    errdefer s.deinit();
    try s.begin("file:///proj");
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{\"positionEncoding\":\"utf-8\"}}}");
    while (s.takeOutgoing()) |b| testing.allocator.free(b);
    return s;
}

fn expectSent(s: *Session, contains: []const u8) !void {
    const body = s.takeOutgoing() orelse return error.NothingSent;
    defer testing.allocator.free(body);
    if (std.mem.indexOf(u8, body, contains) == null) {
        std.debug.print("message: {s}\nshould contain: {s}\n", .{ body, contains });
        return error.WrongMessage;
    }
}

fn reply(s: *Session, id: i64, result_json: []const u8) !void {
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id, result_json });
    defer testing.allocator.free(body);
    try s.receive(body);
}

test "the initialize request says snippets are not supported, so servers send plain text" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try expectSent(&s, "\"completion\":{\"completionItem\":{\"snippetSupport\":false");
}

test "a request asks for the position, invoked or by a trigger character, and gets an id of its own" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestCompletion("file:///a.zig", 3, 7, null);
    try expectSent(&s, "\"method\":\"textDocument/completion\",\"params\":{\"textDocument\":{\"uri\":\"file:///a.zig\"},\"position\":{\"line\":3,\"character\":7},\"context\":{\"triggerKind\":1}}");
    const b = try s.requestCompletion("file:///a.zig", 0, 12, '.');
    try expectSent(&s, "\"context\":{\"triggerKind\":2,\"triggerCharacter\":\".\"}");
    try testing.expect(a != b);
    try testing.expect(a != 1 and b != 1); // 1 was the initialize request
    try testing.expect(s.takeCompletion(a) == null); // nothing has come
}

test "an array of items: label, kind and detail, the text to insert, and the order by sortText" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCompletion("file:///a.zig", 0, 0, null);
    try reply(&s, id,
        \\[{"label":"zeta","kind":3,"detail":"fn () void","insertText":"zeta()","sortText":"2"},
        \\ {"label":"alpha","kind":6,"sortText":"1"},
        \\ {"label":"mid","filterText":"middle"}]
    );
    var c = s.takeCompletion(id).?;
    defer c.deinit(testing.allocator);
    try testing.expectEqual(id, c.id);
    try testing.expect(!c.is_incomplete);
    try testing.expectEqual(@as(usize, 3), c.items.len);
    // sortText "1", "2", then the label "mid" for the one with none
    try testing.expectEqualStrings("alpha", c.items[0].label);
    try testing.expectEqual(@as(u8, 6), c.items[0].kind);
    try testing.expectEqualStrings("", c.items[0].detail);
    try testing.expectEqualStrings("alpha", c.items[0].new_text);
    try testing.expectEqualStrings("alpha", c.items[0].filter_text);
    try testing.expect(!c.items[0].has_range);
    try testing.expectEqualStrings("zeta", c.items[1].label);
    try testing.expectEqual(@as(u8, 3), c.items[1].kind);
    try testing.expectEqualStrings("fn () void", c.items[1].detail);
    try testing.expectEqualStrings("zeta()", c.items[1].new_text); // insertText, not the label
    try testing.expectEqualStrings("mid", c.items[2].label);
    try testing.expectEqual(@as(u8, 0), c.items[2].kind); // none given
    try testing.expectEqualStrings("middle", c.items[2].filter_text);
    try testing.expectEqualStrings("mid", c.items[2].new_text);
    // taken once
    try testing.expect(s.takeCompletion(id) == null);
}

test "a CompletionList says when it is incomplete" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCompletion("file:///a.zig", 0, 0, null);
    try reply(&s, id, "{\"isIncomplete\":true,\"items\":[{\"label\":\"x\"}]}");
    var c = s.takeCompletion(id).?;
    defer c.deinit(testing.allocator);
    try testing.expect(c.is_incomplete);
    try testing.expectEqual(@as(usize, 1), c.items.len);
    try testing.expectEqualStrings("x", c.items[0].label);
}

test "a textEdit gives the range and the text, and wins over insertText; an InsertReplaceEdit gives its insert range" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCompletion("file:///a.zig", 0, 0, null);
    try reply(&s, id,
        \\[{"label":"print","insertText":"ignored","sortText":"a",
        \\  "textEdit":{"range":{"start":{"line":2,"character":4},"end":{"line":2,"character":6}},"newText":"print"}},
        \\ {"label":"foo","sortText":"b",
        \\  "textEdit":{"newText":"foo","insert":{"start":{"line":1,"character":0},"end":{"line":1,"character":1}},
        \\              "replace":{"start":{"line":1,"character":0},"end":{"line":1,"character":3}}}}]
    );
    var c = s.takeCompletion(id).?;
    defer c.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), c.items.len);
    try testing.expectEqualStrings("print", c.items[0].new_text);
    try testing.expect(c.items[0].has_range);
    try testing.expectEqual(@as(usize, 2), c.items[0].start_line);
    try testing.expectEqual(@as(usize, 4), c.items[0].start_col);
    try testing.expectEqual(@as(usize, 2), c.items[0].end_line);
    try testing.expectEqual(@as(usize, 6), c.items[0].end_col);
    try testing.expect(c.items[1].has_range);
    try testing.expectEqual(@as(usize, 1), c.items[1].start_line);
    try testing.expectEqual(@as(usize, 0), c.items[1].start_col);
    try testing.expectEqual(@as(usize, 1), c.items[1].end_col); // the insert range, not the replace range's 3
}

test "a null result and an error are answers with no items" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestCompletion("file:///a.zig", 0, 0, null);
    const b = try s.requestCompletion("file:///a.zig", 0, 0, null);
    try reply(&s, a, "null");
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-32603,\"message\":\"boom\"}}");
    // (the ids are 2 and 3: the initialize request was 1)
    try testing.expectEqual(@as(i64, 2), a);
    try testing.expectEqual(@as(i64, 3), b);
    var ca = s.takeCompletion(a).?;
    defer ca.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ca.items.len);
    var cb = s.takeCompletion(b).?;
    defer cb.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), cb.items.len);
}

test "answers are matched to their requests, whatever order they come in, and ones nobody asked for are ignored" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestCompletion("file:///a.zig", 0, 0, null);
    const b = try s.requestCompletion("file:///a.zig", 1, 0, null);
    try reply(&s, b, "[{\"label\":\"for_b\"}]");
    try testing.expect(s.takeCompletion(a) == null); // a has not been answered
    try reply(&s, 999, "[{\"label\":\"nobody asked\"}]");
    try testing.expect(s.takeCompletion(999) == null);
    var cb = s.takeCompletion(b).?;
    defer cb.deinit(testing.allocator);
    try testing.expectEqualStrings("for_b", cb.items[0].label);
    try reply(&s, a, "[{\"label\":\"for_a\"}]");
    var ca = s.takeCompletion(a).?;
    defer ca.deinit(testing.allocator);
    try testing.expectEqualStrings("for_a", ca.items[0].label);
    // an answer that comes twice is not kept the second time
    try reply(&s, a, "[{\"label\":\"again\"}]");
    try testing.expect(s.takeCompletion(a) == null);
}

test "the handshake still works with a completion request in flight" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    const id = try s.requestCompletion("file:///a.zig", 0, 0, null); // asked too early: the session queues it
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"capabilities\":{}}}");
    try testing.expectEqual(session.State.ready, s.state);
    try reply(&s, id, "[]");
    var c = s.takeCompletion(id).?;
    defer c.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), c.items.len);
}
