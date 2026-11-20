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

test "a rename request names the document, the position and the new name" {
    var s = try ready();
    defer s.deinit();
    _ = try s.requestRename("file:///proj/a.zig", 3, 7, "better");
    try expectSent(&s, &.{ "\"method\":\"textDocument/rename\"", "\"uri\":\"file:///proj/a.zig\"", "\"line\":3", "\"character\":7", "\"newName\":\"better\"" });
}

fn firstEdit(f: session.FileEdits) session.TextEdit {
    return f.edits[0];
}

test "a rename answer in the form of `changes`: the edits of every document, each under its own uri" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    try reply(&s, id, "{\"changes\":{" ++
        "\"file:///proj/a.zig\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":3}},\"newText\":\"n\"}," ++
        "{\"range\":{\"start\":{\"line\":2,\"character\":4},\"end\":{\"line\":2,\"character\":7}},\"newText\":\"n\"}]," ++
        "\"file:///proj/b.zig\":[{\"range\":{\"start\":{\"line\":5,\"character\":1},\"end\":{\"line\":5,\"character\":4}},\"newText\":\"n\"}]}}");
    var r = s.takeEdits(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.message.len);
    try testing.expectEqual(@as(usize, 2), r.files.len);
    var total: usize = 0;
    var saw_a = false;
    var saw_b = false;
    for (r.files) |f| {
        total += f.edits.len;
        if (std.mem.eql(u8, f.uri, "file:///proj/a.zig")) {
            saw_a = true;
            try testing.expectEqual(@as(usize, 2), f.edits.len);
            try testing.expectEqual(@as(usize, 2), f.edits[1].start_line);
        }
        if (std.mem.eql(u8, f.uri, "file:///proj/b.zig")) {
            saw_b = true;
            try testing.expectEqual(@as(usize, 5), firstEdit(f).start_line);
        }
    }
    try testing.expect(saw_a and saw_b);
    try testing.expectEqual(@as(usize, 3), total);
}

test "a rename answer in the form of `documentChanges`: edits per document, file operations skipped" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    try reply(&s, id, "{\"documentChanges\":[" ++
        "{\"kind\":\"rename\",\"oldUri\":\"file:///proj/x.zig\",\"newUri\":\"file:///proj/y.zig\"}," ++
        "{\"textDocument\":{\"uri\":\"file:///proj/a.zig\",\"version\":3},\"edits\":[{\"range\":{\"start\":{\"line\":1,\"character\":0},\"end\":{\"line\":1,\"character\":1}},\"newText\":\"n\"}]}," ++
        "{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"version\":null},\"edits\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"n\",\"annotationId\":\"x\"}]}," ++
        "{\"textDocument\":{\"version\":1},\"edits\":[]}]}");
    var r = s.takeEdits(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 2), r.files.len);
    try testing.expectEqualStrings("file:///proj/a.zig", r.files[0].uri);
    try testing.expectEqualStrings("file:///proj/b.zig", r.files[1].uri);
    try testing.expectEqualStrings("n", r.files[1].edits[0].new_text);
}

test "a rename that cannot be done: null has no message, an error has the server's" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    const b = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    try reply(&s, a, "null");
    const err = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32602,\"message\":\"cannot rename this\"}}}}", .{b});
    defer testing.allocator.free(err);
    try s.receive(err);
    var ra = s.takeEdits(a) orelse return error.NoAnswer;
    defer ra.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), ra.files.len);
    try testing.expectEqual(@as(usize, 0), ra.message.len);
    var rb = s.takeEdits(b) orelse return error.NoAnswer;
    defer rb.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), rb.files.len);
    try testing.expectEqualStrings("cannot rename this", rb.message);
}

test "a rename answer with bad entries keeps the good ones, and one cancelled is freed" {
    var s = try ready();
    defer s.deinit();
    const a = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    try reply(&s, a, "{\"changes\":{\"file:///proj/a.zig\":[3,{\"newText\":\"no range\"},{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"ok\"}],\"file:///proj/b.zig\":\"nope\",\"file:///proj/c.zig\":[]}}");
    var r = s.takeEdits(a) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.files.len); // b: not a list, c: no edits
    try testing.expectEqual(@as(usize, 1), r.files[0].edits.len);
    const b = try s.requestRename("file:///proj/a.zig", 0, 0, "n");
    try reply(&s, b, "{\"changes\":{\"file:///proj/a.zig\":[{\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":1}},\"newText\":\"ok\"}]}}");
    s.cancelEdits(b);
    try testing.expect(s.takeEdits(b) == null);
}

test "a range formatting request names the document, the range and the options" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestRangeFormatting("file:///proj/a.zig", 1, 2, 3, 4, 8, false);
    try expectSent(&s, &.{
        "\"method\":\"textDocument/rangeFormatting\"", "\"uri\":\"file:///proj/a.zig\"",
        "\"start\":{\"line\":1,\"character\":2}",      "\"end\":{\"line\":3,\"character\":4}",
        "\"tabSize\":8",                               "\"insertSpaces\":false",
    });
    const id2 = try s.requestRangeFormatting("file:///proj/a.zig", 0, 0, 1, 0, 4, true);
    try testing.expect(id2 != id);
}

test "a range formatting answer is the edits for the document asked about, like a formatting answer; it can be cancelled" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestRangeFormatting("file:///proj/a.zig", 1, 0, 2, 0, 4, true);
    try reply(&s, id, "[{\"range\":{\"start\":{\"line\":1,\"character\":2},\"end\":{\"line\":1,\"character\":5}},\"newText\":\"x\"}]");
    var r = s.takeEdits(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.files.len);
    try testing.expectEqualStrings("file:///proj/a.zig", r.files[0].uri);
    try testing.expectEqual(@as(usize, 1), r.files[0].edits.len);
    const id2 = try s.requestRangeFormatting("file:///proj/a.zig", 0, 0, 1, 0, 4, true);
    s.cancelEdits(id2);
    try reply(&s, id2, "[]");
    try testing.expect(s.takeEdits(id2) == null);
}

const wsedit = "{\"changes\":{\"file:///proj/a.zig\":[{\"range\":{\"start\":{\"line\":0,\"character\":1},\"end\":{\"line\":0,\"character\":3}},\"newText\":\"\"}]}}";

test "a code action request names the document and the range, and carries an empty context" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCodeActions("file:///proj/a.zig", 1, 2, 3, 4);
    try expectSent(&s, &.{
        "\"method\":\"textDocument/codeAction\"", "\"uri\":\"file:///proj/a.zig\"",
        "\"start\":{\"line\":1,\"character\":2}", "\"end\":{\"line\":3,\"character\":4}",
        "\"diagnostics\":[]",
    });
    const id2 = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    try testing.expect(id2 != id);
}

test "an action with an edit is kept with its title, kind and edits; one that is only a command is skipped" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    try testing.expect(s.takeCodeActions(id) == null); // not come yet
    try reply(&s, id, "[{\"title\":\"Fix it\",\"kind\":\"quickfix\",\"isPreferred\":true,\"edit\":" ++ wsedit ++ "}," ++
        "{\"title\":\"Run it\",\"command\":{\"title\":\"Run it\",\"command\":\"x\"}}," ++
        "{\"title\":\"Extract\",\"edit\":" ++ wsedit ++ "}]");
    var r = s.takeCodeActions(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.message.len);
    try testing.expectEqual(@as(usize, 2), r.actions.len);
    try testing.expectEqualStrings("Fix it", r.actions[0].title);
    try testing.expectEqualStrings("quickfix", r.actions[0].kind);
    try testing.expect(r.actions[0].preferred);
    try testing.expectEqual(@as(usize, 1), r.actions[0].files.len);
    try testing.expectEqualStrings("file:///proj/a.zig", r.actions[0].files[0].uri);
    try testing.expectEqual(@as(usize, 1), r.actions[0].files[0].edits.len);
    try testing.expectEqual(@as(usize, 1), r.actions[0].files[0].edits[0].start_col);
    try testing.expectEqualStrings("Extract", r.actions[1].title);
    try testing.expectEqualStrings("", r.actions[1].kind); // none given
    try testing.expect(!r.actions[1].preferred);
    try testing.expect(s.takeCodeActions(id) == null); // taken once
}

test "an edit in the form of documentChanges is read like a rename's; file operations in it are skipped" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    try reply(&s, id, "[{\"title\":\"A\",\"kind\":\"source.fixAll\",\"edit\":{\"documentChanges\":[" ++
        "{\"kind\":\"create\",\"uri\":\"file:///proj/new.zig\"}," ++
        "{\"textDocument\":{\"uri\":\"file:///proj/b.zig\",\"version\":null},\"edits\":[{\"range\":{\"start\":{\"line\":2,\"character\":0},\"end\":{\"line\":2,\"character\":1}},\"newText\":\"y\"}]}]}}]");
    var r = s.takeCodeActions(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), r.actions.len);
    try testing.expectEqual(@as(usize, 1), r.actions[0].files.len);
    try testing.expectEqualStrings("file:///proj/b.zig", r.actions[0].files[0].uri);
    try testing.expectEqualStrings("y", r.actions[0].files[0].edits[0].new_text);
}

test "null, an empty list, an unreadable result and an error are answers with no actions; an error carries its message" {
    var s = try ready();
    defer s.deinit();
    for ([_][]const u8{ "null", "[]", "7", "{\"a\":1}", "[3,\"x\",{\"title\":\"no edit, no command\"},{\"edit\":" ++ wsedit ++ "}]" }) |result| {
        const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
        try reply(&s, id, result);
        var r = s.takeCodeActions(id) orelse return error.NoAnswer;
        defer r.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 0), r.actions.len); // (the last one has an edit but no title: not an action)
        try testing.expectEqual(@as(usize, 0), r.message.len);
    }
    const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32601,\"message\":\"nope\"}}}}", .{id});
    defer testing.allocator.free(body);
    try s.receive(body);
    var r = s.takeCodeActions(id) orelse return error.NoAnswer;
    defer r.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), r.actions.len);
    try testing.expectEqualStrings("nope", r.message);
}

test "a cancelled code action request's answer is ignored, whether it comes later or has come already" {
    var s = try ready();
    defer s.deinit();
    const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    s.cancelCodeActions(id);
    try reply(&s, id, "[{\"title\":\"A\",\"edit\":" ++ wsedit ++ "}]");
    try testing.expect(s.takeCodeActions(id) == null);
    const id2 = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    try reply(&s, id2, "[{\"title\":\"A\",\"edit\":" ++ wsedit ++ "}]");
    s.cancelCodeActions(id2); // stored already: freed (the leak check sees it)
    try testing.expect(s.takeCodeActions(id2) == null);
}

test "pending and stored code action requests are freed with the session" {
    var s = try ready();
    const id = try s.requestCodeActions("file:///proj/a.zig", 0, 0, 0, 0);
    _ = try s.requestCodeActions("file:///proj/b.zig", 0, 0, 0, 0);
    try reply(&s, id, "[{\"title\":\"A\",\"edit\":" ++ wsedit ++ "}]");
    s.deinit();
}
