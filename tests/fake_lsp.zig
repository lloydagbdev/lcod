//! A language server for the tests, small and predictable. It answers `initialize` (offering UTF-8 positions), and each time a
//! document is opened or changed it publishes diagnostics: an error where the text first says `ERROR`, a warning where it first
//! says `WARN`, and none when it says neither. Any other request is answered with null; `exit` ends it. With `--utf16` it
//! does not offer UTF-8, so a client has to convert columns.
const std = @import("std");
const lsp = @import("lsp");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var offer_utf8 = true;
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--utf16")) offer_utf8 = false;
    }
    const utf16 = !offer_utf8; // columns in the encoding it offered

    var framer = lsp.frame.Framer.init(gpa);
    defer framer.deinit();
    var stdout_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout.interface;
    var in_buf: [4096]u8 = undefined;
    const stdin = std.Io.File.stdin();

    while (true) {
        const got = stdin.readStreaming(io, &.{&in_buf}) catch return;
        if (got == 0) return;
        try framer.push(in_buf[0..got]);
        while (try framer.next()) |body| {
            var parsed = std.json.parseFromSlice(lsp.proto.Value, gpa, body, .{}) catch continue;
            defer parsed.deinit();
            const msg = parsed.value;
            const method = lsp.proto.getString(msg, "method") orelse continue;
            const id = lsp.proto.get(msg, "id");

            if (std.mem.eql(u8, method, "exit")) return;
            if (std.mem.eql(u8, method, "initialize")) {
                const reply = if (offer_utf8)
                    try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id.?, .result = .{ .capabilities = .{ .positionEncoding = "utf-8", .textDocumentSync = 1 } } }, .{})
                else
                    try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id.?, .result = .{ .capabilities = .{ .textDocumentSync = 1 } } }, .{});
                defer gpa.free(reply);
                try send(gpa, out, reply);
            } else if (std.mem.eql(u8, method, "textDocument/didOpen") or std.mem.eql(u8, method, "textDocument/didChange")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const version = lsp.proto.getInt(doc, "version");
                var text: []const u8 = "";
                if (lsp.proto.getString(doc, "text")) |t| text = t;
                if (lsp.proto.get(params, "contentChanges")) |changes| {
                    if (changes == .array and changes.array.items.len > 0) {
                        if (lsp.proto.getString(changes.array.items[0], "text")) |t| text = t;
                    }
                }
                try publish(gpa, out, uri, version, text, utf16);
            } else if (id) |i| {
                const reply = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = i, .result = null }, .{});
                defer gpa.free(reply);
                try send(gpa, out, reply);
            }
        }
    }
}

fn send(gpa: std.mem.Allocator, out: *std.Io.Writer, body: []const u8) !void {
    const framed = try lsp.frame.frame(gpa, body);
    defer gpa.free(framed);
    try out.writeAll(framed);
    try out.flush();
}

/// Where `needle` first is in `text`, as a line and a byte column.
fn find(text: []const u8, needle: []const u8) ?struct { line: usize, col: usize } {
    const at = std.mem.indexOf(u8, text, needle) orelse return null;
    const line = std.mem.count(u8, text[0..at], "\n");
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |nl| nl + 1 else 0;
    return .{ .line = line, .col = at - start };
}

fn publish(gpa: std.mem.Allocator, out: *std.Io.Writer, uri: []const u8, version: ?i64, text: []const u8, utf16: bool) !void {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    var first = true;
    const kinds = [_]struct { word: []const u8, severity: u8, message: []const u8 }{
        .{ .word = "ERROR", .severity = 1, .message = "fake error: found ERROR" },
        .{ .word = "WARN", .severity = 2, .message = "fake warning: found WARN" },
    };
    for (kinds) |k| {
        const p = find(text, k.word) orelse continue;
        if (!first) try list.append(gpa, ',');
        first = false;
        // columns are bytes, or UTF-16 units when that is the encoding the server offered
        var start = p.col;
        var end = p.col + k.word.len;
        if (utf16) {
            var lines = std.mem.splitScalar(u8, text, '\n');
            var n: usize = 0;
            while (lines.next()) |l| : (n += 1) {
                if (n == p.line) {
                    start = lsp.proto.utf16Col(l, p.col);
                    end = lsp.proto.utf16Col(l, p.col + k.word.len);
                    break;
                }
            }
        }
        try list.print(gpa, "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"severity\":{d},\"message\":\"{s}\"}}", .{ p.line, start, p.line, end, k.severity, k.message });
    }
    const body = if (version) |v|
        try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"version\":{d},\"diagnostics\":[{s}]}}}}", .{ uri, v, list.items })
    else
        try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{{\"uri\":\"{s}\",\"diagnostics\":[{s}]}}}}", .{ uri, list.items });
    defer gpa.free(body);
    try send(gpa, out, body);
}
