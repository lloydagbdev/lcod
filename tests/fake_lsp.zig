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

    // the text of each open document, to answer completion at a position in it
    var texts: std.StringHashMapUnmanaged([]u8) = .empty;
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
                const owned = try gpa.dupe(u8, text);
                if (texts.fetchRemove(uri)) |old| {
                    gpa.free(old.key);
                    gpa.free(old.value);
                }
                try texts.put(gpa, try gpa.dupe(u8, uri), owned);
                try publish(gpa, out, uri, version, text, utf16);
            } else if (std.mem.eql(u8, method, "textDocument/completion")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const pos = lsp.proto.get(params, "position") orelse continue;
                const line: usize = @intCast(lsp.proto.getInt(pos, "line") orelse 0);
                const col: usize = @intCast(lsp.proto.getInt(pos, "character") orelse 0);
                try completionReply(gpa, out, id.?, texts.get(uri) orelse "", line, col, utf16);
            } else if (std.mem.eql(u8, method, "textDocument/hover") or std.mem.eql(u8, method, "textDocument/definition")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const pos = lsp.proto.get(params, "position") orelse continue;
                const line: usize = @intCast(lsp.proto.getInt(pos, "line") orelse 0);
                const col: usize = @intCast(lsp.proto.getInt(pos, "character") orelse 0);
                try navigationReply(gpa, out, id.?, std.mem.eql(u8, method, "textDocument/hover"), uri, texts.get(uri) orelse "", line, col);
            } else if (std.mem.eql(u8, method, "textDocument/references")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const pos = lsp.proto.get(params, "position") orelse continue;
                const line: usize = @intCast(lsp.proto.getInt(pos, "line") orelse 0);
                const col: usize = @intCast(lsp.proto.getInt(pos, "character") orelse 0);
                try referencesReply(gpa, out, id.?, uri, texts.get(uri) orelse "", line, col, utf16);
            } else if (std.mem.eql(u8, method, "textDocument/rename")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const pos = lsp.proto.get(params, "position") orelse continue;
                const line: usize = @intCast(lsp.proto.getInt(pos, "line") orelse 0);
                const col: usize = @intCast(lsp.proto.getInt(pos, "character") orelse 0);
                const new_name = lsp.proto.getString(params, "newName") orelse "";
                try renameReply(gpa, out, id.?, uri, texts.get(uri) orelse "", line, col, new_name, utf16);
            } else if (std.mem.eql(u8, method, "textDocument/formatting")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                try formattingReply(gpa, out, id.?, texts.get(uri) orelse "", utf16);
            } else if (std.mem.eql(u8, method, "textDocument/rangeFormatting")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const range = lsp.proto.get(params, "range") orelse continue;
                const start = lsp.proto.get(range, "start") orelse continue;
                const end = lsp.proto.get(range, "end") orelse continue;
                const first: usize = @intCast(lsp.proto.getInt(start, "line") orelse 0);
                var last: usize = @intCast(lsp.proto.getInt(end, "line") orelse 0);
                // a range that ends at the start of a line does not include that line
                if (last > first and (lsp.proto.getInt(end, "character") orelse 0) == 0) last -= 1;
                try formattingReplyIn(gpa, out, id.?, texts.get(uri) orelse "", utf16, first, last);
            } else if (std.mem.eql(u8, method, "textDocument/codeAction")) {
                const params = lsp.proto.get(msg, "params") orelse continue;
                const doc = lsp.proto.get(params, "textDocument") orelse continue;
                const uri = lsp.proto.getString(doc, "uri") orelse continue;
                const range = lsp.proto.get(params, "range") orelse continue;
                const start = lsp.proto.get(range, "start") orelse continue;
                const line: usize = @intCast(lsp.proto.getInt(start, "line") orelse 0);
                try codeActionReply(gpa, out, id.?, uri, texts.get(uri) orelse "", line, utf16);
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

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Answers a completion request at (`line`, `col`): three plain items, and one that names the range of the word before the position.
/// Columns are bytes, or UTF-16 units when that is the encoding the server offered.
fn completionReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, text: []const u8, line: usize, col: usize, utf16: bool) !void {
    var l: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |one| : (n += 1) {
        if (n == line) {
            l = one;
            break;
        }
    }
    const at = if (utf16) lsp.proto.byteOff(l, col) else @min(col, l.len);
    var start = at;
    while (start > 0 and isWord(l[start - 1])) start -= 1;
    const start_col = if (utf16) lsp.proto.utf16Col(l, start) else start;
    // what the server has of the line before the position, so a test can tell it has the text as it is now
    const saw = try std.fmt.allocPrint(gpa, "saw: {s}", .{l[0..at]});
    defer gpa.free(saw);
    const body = try std.json.Stringify.valueAlloc(gpa, .{
        .jsonrpc = "2.0",
        .id = id,
        .result = .{ .isIncomplete = false, .items = .{
            .{ .label = "alpha", .kind = 3, .detail = saw },
            .{ .label = "alphabet", .kind = 6 },
            .{ .label = "beta", .kind = 6 },
            .{ .label = "gamma_ranged", .kind = 3, .textEdit = .{
                .range = .{ .start = .{ .line = line, .character = start_col }, .end = .{ .line = line, .character = col } },
                .newText = "gamma_ranged",
            } },
        } },
    }, .{});
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// Answers hover and definition requests at (`line`, `col`), columns in bytes. Hover on a word says `fn <word>` in a Markdown code fence and
/// `hover <line>:<col>` under it, and says nothing (null) where there is no word. Definition of the word `jump` is a place in `b.zig` next to
/// the document, at line 2, column 4; of any other word, null.
fn navigationReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, hover: bool, uri: []const u8, text: []const u8, line: usize, col: usize) !void {
    var l: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |one| : (n += 1) {
        if (n == line) {
            l = one;
            break;
        }
    }
    const at = @min(col, l.len);
    var start = at;
    while (start > 0 and isWord(l[start - 1])) start -= 1;
    var end = at;
    while (end < l.len and isWord(l[end])) end += 1;
    const word = l[start..end];
    if (word.len == 0) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    if (hover) {
        // a second, long answer for one word, so a test can read past the first line and scroll the box
        const value = if (std.mem.eql(u8, word, "verbose"))
            try std.fmt.allocPrint(gpa, "```zig\nfn {s}() void\n```\n" ++
                "hover line 01\nhover line 02\nhover line 03\nhover line 04\nhover line 05\n" ++
                "hover line 06\nhover line 07\nhover line 08\nhover line 09\nhover line 10\n" ++
                "hover line 11\nhover line 12\nhover line 13\nhover line 14", .{word})
        else
            try std.fmt.allocPrint(gpa, "```zig\nfn {s}\n```\nhover {d}:{d}", .{ word, line, col });
        defer gpa.free(value);
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = .{ .contents = .{ .kind = "markdown", .value = value } } }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    if (!std.mem.eql(u8, word, "jump")) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    const slash = std.mem.lastIndexOfScalar(u8, uri, '/') orelse 0;
    const target = try std.fmt.allocPrint(gpa, "{s}/b.zig", .{uri[0..slash]});
    defer gpa.free(target);
    const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = .{
        .uri = target,
        .range = .{ .start = .{ .line = 2, .character = 4 }, .end = .{ .line = 2, .character = 10 } },
    } }, .{});
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// Answers a formatting request the way a trivial formatter would: one edit per line that ends in blanks, deleting them (columns in UTF-16 units unless the
/// server offered UTF-8), and a late `ERROR` word does not matter. A text that holds the word `NOFORMAT` is answered with an error ("formatting is not
/// supported"), so a test can see how a failing server is shown. An already formatted text is answered with an empty list.
fn formattingReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, text: []const u8, utf16: bool) !void {
    return formattingReplyIn(gpa, out, id, text, utf16, 0, std.math.maxInt(usize));
}

/// The same formatter, for the lines `first` to `last` (inclusive) only: what `textDocument/rangeFormatting` asks for.
fn formattingReplyIn(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, text: []const u8, utf16: bool, first_line: usize, last_line: usize) !void {
    if (std.mem.indexOf(u8, text, "NOFORMAT") != null) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "formatting is not supported" } }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, '[');
    var first = true;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        if (n < first_line or n > last_line) continue;
        const kept = std.mem.trimEnd(u8, l, " \t");
        if (kept.len == l.len) continue;
        var from = kept.len;
        var to = l.len;
        if (utf16) {
            from = lsp.proto.utf16Col(l, kept.len);
            to = lsp.proto.utf16Col(l, l.len);
        }
        if (!first) try list.append(gpa, ',');
        first = false;
        const item = try std.fmt.allocPrint(gpa, "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"\"}}", .{ n, from, n, to });
        defer gpa.free(item);
        try list.appendSlice(gpa, item);
    }
    try list.append(gpa, ']');
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(id, .{}), list.items });
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// Answers a code action request the way a trivial linter would. The text of the whole document is looked at: when a line ends in blanks, the answer has, in this order,
/// "Remove trailing whitespace on line N" (kind `quickfix`, preferred, a `changes` edit; only when the line the range starts on is one), "Remove all trailing whitespace"
/// (kind `source.fixAll`, a `documentChanges` edit for every such line) and "Run the formatter" (a `command` and no edit: a client that cannot run commands must skip it).
/// A document with no such line gets an empty list; one that holds the word `NOACTIONS` an error ("code actions are not supported"). Columns are in UTF-16 units unless the
/// server offered UTF-8.
fn codeActionReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, uri: []const u8, text: []const u8, at_line: usize, utf16: bool) !void {
    if (std.mem.indexOf(u8, text, "NOACTIONS") != null) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32601, .message = "code actions are not supported" } }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    var all: std.ArrayList(u8) = .empty; // the edits of every line, as a JSON array body
    defer all.deinit(gpa);
    var mine: std.ArrayList(u8) = .empty; // the edit of the line asked about
    defer mine.deinit(gpa);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const kept = std.mem.trimEnd(u8, l, " \t");
        if (kept.len == l.len) continue;
        var from = kept.len;
        var to = l.len;
        if (utf16) {
            from = lsp.proto.utf16Col(l, kept.len);
            to = lsp.proto.utf16Col(l, l.len);
        }
        const item = try std.fmt.allocPrint(gpa, "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"\"}}", .{ n, from, n, to });
        defer gpa.free(item);
        if (all.items.len > 0) try all.append(gpa, ',');
        try all.appendSlice(gpa, item);
        if (n == at_line) try mine.appendSlice(gpa, item);
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, '[');
    if (all.items.len > 0) {
        if (mine.items.len > 0) {
            const a = try std.fmt.allocPrint(gpa, "{{\"title\":\"Remove trailing whitespace on line {d}\",\"kind\":\"quickfix\",\"isPreferred\":true,\"edit\":{{\"changes\":{{\"{s}\":[{s}]}}}}}},", .{ at_line + 1, uri, mine.items });
            defer gpa.free(a);
            try list.appendSlice(gpa, a);
        }
        const b = try std.fmt.allocPrint(gpa, "{{\"title\":\"Remove all trailing whitespace\",\"kind\":\"source.fixAll\",\"edit\":{{\"documentChanges\":[{{\"textDocument\":{{\"uri\":\"{s}\",\"version\":null}},\"edits\":[{s}]}}]}}}},", .{ uri, all.items });
        defer gpa.free(b);
        try list.appendSlice(gpa, b);
        try list.appendSlice(gpa, "{\"title\":\"Run the formatter\",\"command\":{\"title\":\"Run the formatter\",\"command\":\"fake.format\"}}");
    }
    try list.append(gpa, ']');
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(id, .{}), list.items });
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// Answers a references request: every whole-word occurrence, in the document asked about, of the word at (`line`, `col`), in the order they are in the text.
/// Columns are in UTF-16 units unless the server offered UTF-8. A position that is not on a word is answered with null. (`col` is in the encoding the
/// server offered: the tests put the caret on ASCII text before it, so the word is found by the byte column when UTF-8 and by UTF-16 units otherwise.)
fn referencesReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, uri: []const u8, text: []const u8, line: usize, col: usize, utf16: bool) !void {
    var l: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |one| : (n += 1) {
        if (n == line) {
            l = one;
            break;
        }
    }
    // the byte column of the position
    var at: usize = 0;
    if (utf16) {
        while (at < l.len and lsp.proto.utf16Col(l, at) < col) at += 1;
    } else at = @min(col, l.len);
    var start = at;
    while (start > 0 and isWord(l[start - 1])) start -= 1;
    var end = at;
    while (end < l.len and isWord(l[end])) end += 1;
    const word = l[start..end];
    if (word.len == 0) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, '[');
    var first = true;
    var all = std.mem.splitScalar(u8, text, '\n');
    var ln: usize = 0;
    while (all.next()) |row| : (ln += 1) {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, row, i, word)) |hit| {
            i = hit + word.len;
            if (hit > 0 and isWord(row[hit - 1])) continue;
            if (hit + word.len < row.len and isWord(row[hit + word.len])) continue;
            const a = if (utf16) lsp.proto.utf16Col(row, hit) else hit;
            const b = if (utf16) lsp.proto.utf16Col(row, hit + word.len) else hit + word.len;
            if (!first) try list.append(gpa, ',');
            first = false;
            const item = try std.fmt.allocPrint(gpa, "{{\"uri\":\"{s}\",\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}}}}", .{ uri, ln, a, ln, b });
            defer gpa.free(item);
            try list.appendSlice(gpa, item);
        }
    }
    try list.append(gpa, ']');
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{s}}}", .{ std.json.fmt(id, .{}), list.items });
    defer gpa.free(body);
    try send(gpa, out, body);
}

/// Answers a rename request with a `WorkspaceEdit` (`changes`): every whole-word occurrence, in the document asked about, of the word at (`line`, `col`)
/// becomes `new_name`. The word `shared` is also in `b.zig`, next to the document, at line 0, column 0 (the tests write it there): that file gets an edit too.
/// A position that is not on a word is answered with null, and a new name that holds a space with the error "invalid name".
fn renameReply(gpa: std.mem.Allocator, out: *std.Io.Writer, id: lsp.proto.Value, uri: []const u8, text: []const u8, line: usize, col: usize, new_name: []const u8, utf16: bool) !void {
    if (std.mem.indexOfScalar(u8, new_name, ' ') != null) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = -32602, .message = "invalid name" } }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    var l: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |one| : (n += 1) {
        if (n == line) {
            l = one;
            break;
        }
    }
    var at: usize = 0;
    if (utf16) {
        while (at < l.len and lsp.proto.utf16Col(l, at) < col) at += 1;
    } else at = @min(col, l.len);
    var start = at;
    while (start > 0 and isWord(l[start - 1])) start -= 1;
    var end = at;
    while (end < l.len and isWord(l[end])) end += 1;
    const word = l[start..end];
    if (word.len == 0) {
        const body = try std.json.Stringify.valueAlloc(gpa, .{ .jsonrpc = "2.0", .id = id, .result = null }, .{});
        defer gpa.free(body);
        return send(gpa, out, body);
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    var all = std.mem.splitScalar(u8, text, '\n');
    var ln: usize = 0;
    var first = true;
    while (all.next()) |row| : (ln += 1) {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, row, i, word)) |hit| {
            i = hit + word.len;
            if (hit > 0 and isWord(row[hit - 1])) continue;
            if (hit + word.len < row.len and isWord(row[hit + word.len])) continue;
            const a = if (utf16) lsp.proto.utf16Col(row, hit) else hit;
            const b = if (utf16) lsp.proto.utf16Col(row, hit + word.len) else hit + word.len;
            if (!first) try list.append(gpa, ',');
            first = false;
            const item = try std.fmt.allocPrint(gpa, "{{\"range\":{{\"start\":{{\"line\":{d},\"character\":{d}}},\"end\":{{\"line\":{d},\"character\":{d}}}}},\"newText\":\"{s}\"}}", .{ ln, a, ln, b, new_name });
            defer gpa.free(item);
            try list.appendSlice(gpa, item);
        }
    }
    var other: []u8 = &.{};
    defer gpa.free(other);
    if (std.mem.eql(u8, word, "shared")) {
        const slash = std.mem.lastIndexOfScalar(u8, uri, '/') orelse 0;
        other = try std.fmt.allocPrint(gpa, ",\"{s}/b.zig\":[{{\"range\":{{\"start\":{{\"line\":0,\"character\":0}},\"end\":{{\"line\":0,\"character\":6}}}},\"newText\":\"{s}\"}}]", .{ uri[0..slash], new_name });
    }
    const body = try std.fmt.allocPrint(gpa, "{{\"jsonrpc\":\"2.0\",\"id\":{f},\"result\":{{\"changes\":{{\"{s}\":[{s}]{s}}}}}}}", .{ std.json.fmt(id, .{}), uri, list.items, other });
    defer gpa.free(body);
    try send(gpa, out, body);
}
