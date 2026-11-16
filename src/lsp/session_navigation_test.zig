//! Hover and go-to-definition in the language-server session: the requests, and the answers in all the shapes servers send them. These tests
//! are the specification; the implementation is in `session.zig`.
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

fn hoverText(s: *Session, id: i64) ![]u8 {
    var h = s.takeHover(id) orelse return error.NoAnswer;
    defer h.deinit(testing.allocator);
    return testing.allocator.dupe(u8, h.text);
}

test "the initialize request says plain text and Markdown are understood for hover" {
    var s = Session.init(testing.allocator);
    defer s.deinit();
    try s.begin("file:///proj");
    try expectSent(&s, "\"hover\":{\"contentFormat\":[\"plaintext\",\"markdown\"]}");
}

test "a hover request names the document and the position" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestHover("file:///proj/a.zig", 3, 7);
    try expectSent(&s, "\"method\":\"textDocument/hover\"");
    const id2 = try s.requestHover("file:///proj/a.zig", 4, 2);
    try testing.expect(id2 != id);
    try expectSent(&s, "\"uri\":\"file:///proj/a.zig\"");
}

test "the position goes out as a line and a character" {
    var s = try ready();
    defer s.deinit();
    _ = try s.requestHover("file:///proj/a.zig", 3, 7);
    try expectSent(&s, "\"position\":{\"line\":3,\"character\":7}");
}

test "hover answers: Markdown with a code fence, plain strings, marked strings, a list of them, nothing" {
    var s = try ready();
    defer s.deinit();

    var id = try s.requestHover("file:///a", 0, 0);
    try testing.expect(s.takeHover(id) == null); // not answered yet
    try reply(&s, id, "{\"contents\":{\"kind\":\"markdown\",\"value\":\"```zig\\nfn f() void\\n```\\nDoes things.\"}}");
    var text = try hoverText(&s, id);
    try testing.expectEqualStrings("fn f() void\nDoes things.", text);
    testing.allocator.free(text);
    try testing.expect(s.takeHover(id) == null); // taken once

    id = try s.requestHover("file:///a", 0, 0);
    try reply(&s, id, "{\"contents\":\"just a string\"}");
    text = try hoverText(&s, id);
    try testing.expectEqualStrings("just a string", text);
    testing.allocator.free(text);

    id = try s.requestHover("file:///a", 0, 0);
    try reply(&s, id, "{\"contents\":{\"language\":\"zig\",\"value\":\"const x: u32\"}}");
    text = try hoverText(&s, id);
    try testing.expectEqualStrings("const x: u32", text);
    testing.allocator.free(text);

    id = try s.requestHover("file:///a", 0, 0);
    try reply(&s, id, "{\"contents\":[\"first\",{\"language\":\"zig\",\"value\":\"second\"}]}");
    text = try hoverText(&s, id);
    try testing.expectEqualStrings("first\nsecond", text);
    testing.allocator.free(text);

    id = try s.requestHover("file:///a", 0, 0);
    try reply(&s, id, "null");
    text = try hoverText(&s, id);
    try testing.expectEqualStrings("", text);
    testing.allocator.free(text);

    id = try s.requestHover("file:///a", 0, 0);
    try s.receive("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32603,\"message\":\"boom\"}}"); // an id nobody asked: ignored
    const err = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32603,\"message\":\"boom\"}}}}", .{id});
    defer testing.allocator.free(err);
    try s.receive(err);
    text = try hoverText(&s, id);
    try testing.expectEqualStrings("", text);
    testing.allocator.free(text);
}

test "definition answers: one Location, a list, LocationLinks (the selection range), nothing" {
    var s = try ready();
    defer s.deinit();

    var id = try s.requestDefinition("file:///proj/a.zig", 2, 5);
    try expectSent(&s, "\"method\":\"textDocument/definition\"");
    try testing.expect(s.takeDefinition(id) == null);
    try reply(&s, id, "{\"uri\":\"file:///proj/b.zig\",\"range\":{\"start\":{\"line\":9,\"character\":4},\"end\":{\"line\":9,\"character\":8}}}");
    var d = s.takeDefinition(id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 1), d.places.len);
    try testing.expectEqualStrings("file:///proj/b.zig", d.places[0].uri);
    try testing.expectEqual(@as(usize, 9), d.places[0].line);
    try testing.expectEqual(@as(usize, 4), d.places[0].col);
    d.deinit(testing.allocator);

    id = try s.requestDefinition("file:///proj/a.zig", 2, 5);
    try reply(&s, id, "[{\"uri\":\"file:///x\",\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":1}}},{\"uri\":\"file:///y\",\"range\":{\"start\":{\"line\":2,\"character\":3},\"end\":{\"line\":2,\"character\":4}}}]");
    d = s.takeDefinition(id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 2), d.places.len);
    try testing.expectEqualStrings("file:///y", d.places[1].uri);
    try testing.expectEqual(@as(usize, 3), d.places[1].col);
    d.deinit(testing.allocator);

    id = try s.requestDefinition("file:///proj/a.zig", 2, 5);
    try reply(&s, id, "[{\"targetUri\":\"file:///z\",\"targetRange\":{\"start\":{\"line\":4,\"character\":0},\"end\":{\"line\":8,\"character\":1}},\"targetSelectionRange\":{\"start\":{\"line\":4,\"character\":10},\"end\":{\"line\":4,\"character\":14}}}]");
    d = s.takeDefinition(id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 1), d.places.len);
    try testing.expectEqualStrings("file:///z", d.places[0].uri);
    try testing.expectEqual(@as(usize, 4), d.places[0].line);
    try testing.expectEqual(@as(usize, 10), d.places[0].col); // the name, not the whole declaration
    d.deinit(testing.allocator);

    id = try s.requestDefinition("file:///proj/a.zig", 2, 5);
    try reply(&s, id, "null");
    d = s.takeDefinition(id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 0), d.places.len);
    d.deinit(testing.allocator);

    id = try s.requestDefinition("file:///proj/a.zig", 2, 5);
    try reply(&s, id, "[]");
    d = s.takeDefinition(id) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 0), d.places.len);
    d.deinit(testing.allocator);
}

test "completion, hover and definition answers are routed by id and do not mix" {
    var s = try ready();
    defer s.deinit();
    const c = try s.requestCompletion("file:///a", 0, 0, null);
    const h = try s.requestHover("file:///a", 0, 0);
    const d = try s.requestDefinition("file:///a", 0, 0);
    try reply(&s, d, "null");
    try reply(&s, h, "{\"contents\":\"x\"}");
    try reply(&s, c, "[]");
    try testing.expect(s.takeCompletion(h) == null);
    var dd = s.takeDefinition(d) orelse return error.NoAnswer;
    dd.deinit(testing.allocator);
    var hh = s.takeHover(h) orelse return error.NoAnswer;
    try testing.expectEqualStrings("x", hh.text);
    hh.deinit(testing.allocator);
    var cc = s.takeCompletion(c) orelse return error.NoAnswer;
    cc.deinit(testing.allocator);
}

test "a superseded hover or definition is cancelled: its answer is not kept, and one already stored is freed" {
    var s = try ready();
    defer s.deinit();

    const first = try s.requestHover("file:///a", 0, 0);
    const second = try s.requestHover("file:///a", 1, 0);
    s.cancelHover(first); // what the runtime does when the newer request replaces it
    try testing.expectEqual(@as(usize, 1), s.pending_hovers.items.len);
    try reply(&s, first, "{\"contents\":\"old\"}"); // too late: ignored
    try testing.expectEqual(@as(usize, 1), s.pending_hovers.items.len);
    try testing.expectEqual(@as(usize, 0), s.hovers.items.len);
    try reply(&s, second, "{\"contents\":\"new\"}");
    try testing.expectEqual(@as(usize, 0), s.pending_hovers.items.len);
    try testing.expectEqual(@as(usize, 1), s.hovers.items.len);
    var h = s.takeHover(second) orelse return error.NoAnswer;
    try testing.expectEqualStrings("new", h.text);
    h.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.hovers.items.len);

    // an answer already stored when the cancel arrives is freed too (the testing allocator checks the leak)
    const third = try s.requestHover("file:///a", 2, 0);
    try reply(&s, third, "{\"contents\":\"kept?\"}");
    try testing.expectEqual(@as(usize, 1), s.hovers.items.len);
    s.cancelHover(third);
    try testing.expectEqual(@as(usize, 0), s.hovers.items.len);
    try testing.expectEqual(@as(usize, 0), s.pending_hovers.items.len);

    // both answered before the cancel: only the second is taken, and the first's text is freed
    const fourth = try s.requestHover("file:///a", 3, 0);
    const fifth = try s.requestHover("file:///a", 4, 0);
    try reply(&s, fourth, "{\"contents\":\"superseded\"}");
    try reply(&s, fifth, "{\"contents\":\"latest\"}");
    try testing.expectEqual(@as(usize, 0), s.pending_hovers.items.len);
    try testing.expectEqual(@as(usize, 2), s.hovers.items.len);
    s.cancelHover(fourth);
    try testing.expectEqual(@as(usize, 1), s.hovers.items.len);
    var latest = s.takeHover(fifth) orelse return error.NoAnswer;
    try testing.expectEqualStrings("latest", latest.text);
    latest.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.hovers.items.len);

    const d1 = try s.requestDefinition("file:///a", 0, 0);
    const d2 = try s.requestDefinition("file:///a", 1, 0);
    s.cancelDefinition(d1);
    try testing.expectEqual(@as(usize, 1), s.pending_definitions.items.len);
    try reply(&s, d1, "[{\"uri\":\"file:///old\",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}}}]");
    try testing.expectEqual(@as(usize, 0), s.definitions.items.len);
    try reply(&s, d2, "[{\"uri\":\"file:///new\",\"range\":{\"start\":{\"line\":2,\"character\":3},\"end\":{\"line\":2,\"character\":4}}}]");
    try testing.expectEqual(@as(usize, 0), s.pending_definitions.items.len);
    var d = s.takeDefinition(d2) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 1), d.places.len);
    try testing.expectEqualStrings("file:///new", d.places[0].uri);
    d.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), s.definitions.items.len);

    const d3 = try s.requestDefinition("file:///a", 2, 0);
    try reply(&s, d3, "null");
    try testing.expectEqual(@as(usize, 1), s.definitions.items.len);
    s.cancelDefinition(d3);
    try testing.expectEqual(@as(usize, 0), s.definitions.items.len);
    try testing.expectEqual(@as(usize, 0), s.pending_definitions.items.len);
}

test "completion has the same cancel: a superseded answer is ignored, and a stored one freed" {
    var s = try ready();
    defer s.deinit();

    const first = try s.requestCompletion("file:///a", 0, 0, null);
    const second = try s.requestCompletion("file:///a", 0, 1, null);
    s.cancelCompletion(first);
    try testing.expectEqual(@as(usize, 1), s.pending_completions.items.len);
    try reply(&s, first, "[]");
    try testing.expectEqual(@as(usize, 0), s.completions.items.len);
    try reply(&s, second, "[{\"label\":\"a\",\"detail\":\"d\"}]");
    try testing.expectEqual(@as(usize, 0), s.pending_completions.items.len);
    try testing.expectEqual(@as(usize, 1), s.completions.items.len);
    var c = s.takeCompletion(second) orelse return error.NoAnswer;
    try testing.expectEqual(@as(usize, 1), c.items.len);
    try testing.expectEqualStrings("a", c.items[0].label);
    c.deinit(testing.allocator);

    const third = try s.requestCompletion("file:///a", 0, 2, null);
    try reply(&s, third, "[{\"label\":\"b\"}]");
    try testing.expectEqual(@as(usize, 1), s.completions.items.len);
    s.cancelCompletion(third);
    try testing.expectEqual(@as(usize, 0), s.completions.items.len);
    try testing.expectEqual(@as(usize, 0), s.pending_completions.items.len);
}
