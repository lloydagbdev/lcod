//! Which language server a language gets: the defaults come from the language table (`syntax.table`), the environment replaces them
//! (`FUGON_LSP_<NAME>` for every language, not only the ones that have a server), and the language id sent with a document is the table's.
const std = @import("std");
const syntax = @import("syntax");
const core = @import("root.zig");
const runtime_lsp = @import("runtime_lsp.zig");

const testing = std.testing;

test "the default server of every language is the table's" {
    const state: runtime_lsp.State = .{};
    for (syntax.table) |row| {
        const got = state.commands.get(row.lang);
        if (row.server) |want| {
            try testing.expectEqual(want.len, got.?.len);
            for (want, got.?) |a, b| try testing.expectEqualStrings(a, b);
        } else {
            try testing.expect(got == null);
        }
    }
}

test "the language id a server is told is the table's" {
    for (syntax.table) |row| try testing.expectEqualStrings(row.id, runtime_lsp.languageId(row.lang));
}

test "the environment names a server for any language, including one that has none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    var rt = try core.Runtime.init(testing.allocator, testing.io, root, "scratch", "");
    defer rt.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("FUGON_LSP_JSON", "vscode-json-languageserver --stdio");
    try env.put("FUGON_LSP_ZIG", "my-zls");
    try rt.configureServers(arena.allocator(), &env);
    const json = rt.lsp.commands.get(.json).?;
    try testing.expectEqual(@as(usize, 2), json.len);
    try testing.expectEqualStrings("vscode-json-languageserver", json[0]);
    try testing.expectEqualStrings("--stdio", json[1]);
    try testing.expectEqualStrings("my-zls", rt.lsp.commands.get(.zig).?[0]);
    try testing.expectEqualStrings("clangd", rt.lsp.commands.get(.c).?[0]); // not named: unchanged
}

test "a host's --help can list the variables" {
    try testing.expectEqual(syntax.table.len, core.server_env_names.len);
    var found_json = false;
    for (core.server_env_names) |n| found_json = found_json or std.mem.eql(u8, n, "FUGON_LSP_JSON");
    try testing.expect(found_json);
}

test "the servers of the common languages" {
    const state: runtime_lsp.State = .{};
    try testing.expectEqualStrings("pyright-langserver", state.commands.get(.python).?[0]);
    try testing.expectEqualStrings("csharp-ls", state.commands.get(.c_sharp).?[0]);
    try testing.expect(state.commands.get(.sql) == null); // dialects differ: highlighting only
    // JavaScript, TypeScript and TSX are three languages with one server program (each gets its own session, told its own language id)
    for ([_]syntax.Lang{ .javascript, .typescript, .tsx }) |l| try testing.expectEqualStrings("typescript-language-server", state.commands.get(l).?[0]);
    try testing.expectEqualStrings("typescriptreact", runtime_lsp.languageId(.tsx));
    try testing.expectEqualStrings("csharp", runtime_lsp.languageId(.c_sharp));
    try testing.expectEqualStrings("shellscript", runtime_lsp.languageId(.bash));
}

test "a language with an underscore in its name has the variable FUGON_LSP_C_SHARP" {
    try testing.expectEqualStrings("FUGON_LSP_C_SHARP", syntax.serverEnvName(.c_sharp));
}

test "the servers of the second group of languages" {
    const state: runtime_lsp.State = .{};
    try testing.expectEqualStrings("rust-analyzer", state.commands.get(.rust).?[0]);
    try testing.expectEqualStrings("gopls", state.commands.get(.go).?[0]);
    try testing.expectEqualStrings("clangd", state.commands.get(.cpp).?[0]); // C and C++ share the program (each language its own session)
    try testing.expect(state.commands.get(.make) == null);
    try testing.expectEqualStrings("makefile", runtime_lsp.languageId(.make));
}
