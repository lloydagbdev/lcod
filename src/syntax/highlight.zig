//! The vocabulary of syntax colouring, with no tree-sitter in it: which language a file is, which colour group a query
//! capture belongs to, and what a coloured span is. Ported from the author's zcod, reduced to the
//! languages this build carries and to byte ranges in place of (row, column) positions. The parser is in `syntax.zig`.
const std = @import("std");

/// The languages with a grammar in this build. One more is a dependency in `build.zig.zon`, a line in `build.zig` and a row of `table`.
pub const Lang = enum { zig, c, json, markdown, python, c_sharp, sql, javascript, typescript, tsx, html, css, yaml, toml, bash, rust, go, cpp, java, kotlin, dockerfile, make, xml, lua, php, ruby };

/// Everything the editor knows about a language, in one place: `langForPath`, the language-server table and the language id the server
/// is told, the environment variables that replace a server, and `--help` all read it.
pub const Info = struct {
    lang: Lang,
    /// The language id a server is told in `textDocument/didOpen` (`zig`, `csharp`, `typescriptreact`...).
    id: []const u8,
    /// Extensions with their dot, lower case (`.zig`); matched ignoring case.
    extensions: []const []const u8 = &.{},
    /// Whole file names (`build.zig.zon`, `Makefile`, `.bashrc`), matched exactly; a name wins over an extension.
    names: []const []const u8 = &.{},
    /// The command that starts the language's server, or null when it has none. Replaceable with `FUGON_LSP_<NAME>` (`serverEnvName`).
    server: ?[]const []const u8 = null,
};

/// One row per `Lang`, in the order of the enum, so `info` is an index.
pub const table = [_]Info{
    .{ .lang = .zig, .id = "zig", .extensions = &.{ ".zig", ".zon" }, .names = &.{"build.zig.zon"}, .server = &.{"zls"} },
    .{ .lang = .c, .id = "c", .extensions = &.{ ".c", ".h" }, .server = &.{"clangd"} },
    .{ .lang = .json, .id = "json", .extensions = &.{ ".json", ".jsonc" } },
    .{ .lang = .markdown, .id = "markdown", .extensions = &.{ ".md", ".markdown" }, .server = &.{ "marksman", "server" } },
    .{ .lang = .python, .id = "python", .extensions = &.{ ".py", ".pyi", ".pyw" }, .server = &.{ "pyright-langserver", "--stdio" } },
    .{ .lang = .c_sharp, .id = "csharp", .extensions = &.{ ".cs", ".csx" }, .server = &.{"csharp-ls"} },
    .{ .lang = .sql, .id = "sql", .extensions = &.{".sql"} },
    .{ .lang = .javascript, .id = "javascript", .extensions = &.{ ".js", ".mjs", ".cjs", ".jsx" }, .server = &.{ "typescript-language-server", "--stdio" } },
    .{ .lang = .typescript, .id = "typescript", .extensions = &.{ ".ts", ".mts", ".cts" }, .server = &.{ "typescript-language-server", "--stdio" } },
    .{ .lang = .tsx, .id = "typescriptreact", .extensions = &.{".tsx"}, .server = &.{ "typescript-language-server", "--stdio" } },
    .{ .lang = .html, .id = "html", .extensions = &.{ ".html", ".htm" }, .server = &.{ "vscode-html-language-server", "--stdio" } },
    .{ .lang = .css, .id = "css", .extensions = &.{".css"}, .server = &.{ "vscode-css-language-server", "--stdio" } },
    .{ .lang = .yaml, .id = "yaml", .extensions = &.{ ".yml", ".yaml" }, .server = &.{ "yaml-language-server", "--stdio" } },
    .{ .lang = .toml, .id = "toml", .extensions = &.{".toml"}, .names = &.{"Cargo.lock"}, .server = &.{ "taplo", "lsp", "stdio" } },
    .{
        .lang = .bash,
        .id = "shellscript",
        .extensions = &.{ ".sh", ".bash", ".zsh" },
        .names = &.{ ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".bash_aliases", ".profile", ".zshrc", ".zshenv", ".zprofile", ".zlogin" },
        .server = &.{ "bash-language-server", "start" },
    },
    .{ .lang = .rust, .id = "rust", .extensions = &.{".rs"}, .server = &.{"rust-analyzer"} },
    .{ .lang = .go, .id = "go", .extensions = &.{".go"}, .server = &.{"gopls"} },
    .{ .lang = .cpp, .id = "cpp", .extensions = &.{ ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx", ".ipp", ".tpp", ".inl" }, .server = &.{"clangd"} },
    .{ .lang = .java, .id = "java", .extensions = &.{".java"}, .server = &.{"jdtls"} },
    .{ .lang = .kotlin, .id = "kotlin", .extensions = &.{ ".kt", ".kts" }, .server = &.{"kotlin-language-server"} },
    .{ .lang = .dockerfile, .id = "dockerfile", .extensions = &.{".dockerfile"}, .names = &.{ "Dockerfile", "Containerfile" }, .server = &.{ "docker-langserver", "--stdio" } },
    .{ .lang = .make, .id = "makefile", .extensions = &.{ ".mk", ".mak" }, .names = &.{ "Makefile", "makefile", "GNUmakefile" } },
    .{
        .lang = .xml,
        .id = "xml",
        .extensions = &.{ ".xml", ".csproj", ".fsproj", ".vbproj", ".props", ".targets", ".svg", ".xaml", ".xsl", ".xslt", ".plist", ".resx", ".nuspec" },
        .server = &.{"lemminx"},
    },
    .{ .lang = .lua, .id = "lua", .extensions = &.{".lua"}, .server = &.{"lua-language-server"} },
    .{ .lang = .php, .id = "php", .extensions = &.{ ".php", ".phtml" }, .server = &.{ "intelephense", "--stdio" } },
    .{ .lang = .ruby, .id = "ruby", .extensions = &.{ ".rb", ".rake", ".gemspec" }, .names = &.{ "Gemfile", "Rakefile" }, .server = &.{ "solargraph", "stdio" } },
};

/// The row of a language.
pub fn info(lang: Lang) *const Info {
    return &table[@backingInt(lang)];
}

/// The longest name `langForName` looks at: the longest real name in the table is far shorter, and a fence's info string is
/// text the writer chose, so the lookup has a bound (a name past it is simply no language).
pub const max_name_bytes: usize = 64;

/// Names a fence or an injection uses that are in none of a language's columns: the programs people write on a fence
/// (`node`) and the spellings of a language outside its own files (`c++`, `c#`, `shell`).
const aliases = [_]struct { name: []const u8, lang: Lang }{
    .{ .name = "node", .lang = .javascript },
    .{ .name = "nodejs", .lang = .javascript },
    .{ .name = "shell", .lang = .bash },
    .{ .name = "c++", .lang = .cpp },
    .{ .name = "c#", .lang = .c_sharp },
};

/// The language a name stands for, as a code fence or an injection names it (`python`, `py`, `js`, `c++`, `C#`, `sh`, `yml`): ignoring case, the language's `title`, its tag name, its language `id`,
/// one of its extensions without the dot, or one of its interpreters; a trailing version (digits and dots) is taken off the name first (`python3` is `python`). Null for a name no language has,
/// for the empty name, and for a name of more than 64 bytes. Any bytes are fine.
pub fn langForName(name: []const u8) ?Lang {
    if (name.len == 0 or name.len > max_name_bytes) return null;
    // "python3", "python3.11", "python3.11." -> "python"; a name of nothing but a version is no language
    var end = name.len;
    while (end > 0 and (std.ascii.isDigit(name[end - 1]) or name[end - 1] == '.')) end -= 1;
    if (end == 0) return null;
    const base = name[0..end];
    for (table) |row| {
        if (std.ascii.eqlIgnoreCase(base, @tagName(row.lang))) return row.lang;
        if (std.ascii.eqlIgnoreCase(base, row.id)) return row.lang;
        for (row.extensions) |e| if (std.ascii.eqlIgnoreCase(base, e[1..])) return row.lang;
        for (row.names) |n| if (std.ascii.eqlIgnoreCase(base, n)) return row.lang;
        for (aliases) |a| if (a.lang == row.lang and std.ascii.eqlIgnoreCase(base, a.name)) return row.lang;
    }
    return null;
}

/// The environment variable that replaces the server of a language: `FUGON_LSP_` and the language's name in capitals (`FUGON_LSP_ZIG`,
/// `FUGON_LSP_C_SHARP`). A string known at compile time.
pub fn serverEnvName(comptime lang: Lang) []const u8 {
    const name = comptime blk: {
        var upper: [@tagName(lang).len]u8 = undefined;
        for (@tagName(lang), 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
        break :blk upper;
    };
    return std.fmt.comptimePrint("FUGON_LSP_{s}", .{name});
}

/// `serverEnvName` of every language, for `--help` and for `Runtime.configureServers`.
pub const server_env_names: []const []const u8 = blk: {
    var names: [table.len][]const u8 = undefined;
    for (table, 0..) |row, i| names[i] = serverEnvName(row.lang);
    const final = names;
    break :blk &final;
};

/// The language for a file name, or null (plain text): an exact name first, then the extension.
pub fn langForPath(path: []const u8) ?Lang {
    const base = std.fs.path.basename(path);
    for (table) |row| {
        for (row.names) |name| if (std.mem.eql(u8, name, base)) return row.lang;
    }
    const ext = std.fs.path.extension(base);
    for (table) |row| {
        for (row.extensions) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return row.lang;
    }
    return null;
}

/// The colours a span can have. Few on purpose: a theme assigns one colour to each, and queries from different grammars all
/// fold into these.
pub const Group = enum { comment, string, number, keyword, constant, function, type, property, operator, punctuation };

/// The group for a query capture name (`function.method.call` is a function), or null when it should not be coloured
/// (`variable`, `spell`, `none`, ...).
pub fn groupOf(name: []const u8) ?Group {
    const eq = std.mem.eql;
    const sw = std.mem.startsWith;
    if (sw(u8, name, "comment")) return .comment;
    if (sw(u8, name, "string") or sw(u8, name, "character") or sw(u8, name, "text.literal") or
        sw(u8, name, "markup.raw") or eq(u8, name, "escape")) return .string;
    if (sw(u8, name, "number") or sw(u8, name, "float") or sw(u8, name, "constant.numeric")) return .number;
    if (sw(u8, name, "keyword") or sw(u8, name, "conditional") or sw(u8, name, "repeat") or
        sw(u8, name, "include") or sw(u8, name, "exception") or sw(u8, name, "storageclass") or
        sw(u8, name, "import") or sw(u8, name, "tag") or sw(u8, name, "text.title") or
        sw(u8, name, "markup.heading")) return .keyword;
    if (sw(u8, name, "constant") or eq(u8, name, "boolean") or sw(u8, name, "variable.builtin") or
        sw(u8, name, "text.uri") or sw(u8, name, "text.reference") or sw(u8, name, "markup.link")) return .constant;
    if (sw(u8, name, "function") or sw(u8, name, "method")) return .function;
    if (sw(u8, name, "type") or sw(u8, name, "constructor") or sw(u8, name, "label") or
        sw(u8, name, "module") or sw(u8, name, "attribute")) return .type;
    if (sw(u8, name, "property") or sw(u8, name, "field") or sw(u8, name, "variable.member") or
        sw(u8, name, "variable.parameter") or eq(u8, name, "parameter")) return .property;
    if (sw(u8, name, "operator")) return .operator;
    if (sw(u8, name, "punctuation") or eq(u8, name, "delimiter")) return .punctuation;
    return null;
}

/// A coloured range of the text, in bytes; may span several lines. Half-open.
pub const Span = struct { start: usize, end: usize, group: Group };

test "file names to languages" {
    try std.testing.expectEqual(Lang.zig, langForPath("src/main.zig").?);
    try std.testing.expectEqual(Lang.zig, langForPath("build.zig.zon").?);
    try std.testing.expectEqual(Lang.c, langForPath("/a/b/x.H").?);
    try std.testing.expectEqual(Lang.json, langForPath("package.json").?);
    try std.testing.expect(langForPath("notes.txt") == null);
    try std.testing.expect(langForPath("README") == null);
}

test "capture names fold into groups by prefix" {
    try std.testing.expectEqual(Group.function, groupOf("function.method.call").?);
    try std.testing.expectEqual(Group.keyword, groupOf("keyword.import").?);
    try std.testing.expectEqual(Group.comment, groupOf("comment.documentation").?);
    try std.testing.expectEqual(Group.constant, groupOf("variable.builtin").?);
    try std.testing.expectEqual(Group.property, groupOf("variable.parameter").?);
    try std.testing.expectEqual(Group.number, groupOf("number.float").?);
    try std.testing.expect(groupOf("variable") == null);
    try std.testing.expect(groupOf("spell") == null);
    try std.testing.expect(groupOf("none") == null);
}

test "the table has one row per language, in the order of the enum" {
    try std.testing.expectEqual(@typeInfo(Lang).@"enum".field_names.len, table.len);
    for (std.enums.values(Lang), 0..) |lang, i| {
        try std.testing.expectEqual(lang, table[i].lang);
        try std.testing.expectEqual(lang, info(lang).lang);
        try std.testing.expect(info(lang).id.len > 0);
    }
}

test "the table is well formed: extensions with a dot in lower case, no extension or name claimed by two languages" {
    for (table, 0..) |row, i| {
        for (row.extensions) |e| {
            try std.testing.expect(e.len > 1 and e[0] == '.');
            for (e) |ch| try std.testing.expect(!std.ascii.isUpper(ch));
        }
        for (table[i + 1 ..]) |other| {
            for (row.extensions) |e| for (other.extensions) |f| try std.testing.expect(!std.mem.eql(u8, e, f));
            for (row.names) |n| for (other.names) |m| try std.testing.expect(!std.mem.eql(u8, n, m));
        }
        if (row.server) |argv| try std.testing.expect(argv.len > 0);
    }
}

test "every extension and name in the table finds its language, whatever the folder and the case" {
    for (table) |row| {
        for (row.extensions) |e| {
            var buf: [64]u8 = undefined;
            const upper = std.ascii.upperString(&buf, e);
            const path = try std.fmt.allocPrint(std.testing.allocator, "some/dir/file{s}", .{upper});
            defer std.testing.allocator.free(path);
            try std.testing.expectEqual(row.lang, langForPath(path).?);
        }
        for (row.names) |n| {
            const path = try std.fmt.allocPrint(std.testing.allocator, "/a/b/{s}", .{n});
            defer std.testing.allocator.free(path);
            try std.testing.expectEqual(row.lang, langForPath(path).?);
        }
    }
}

test "an exact name wins over the extension, and a dot file with no extension is plain" {
    try std.testing.expectEqual(Lang.zig, langForPath("sub/build.zig.zon").?);
    try std.testing.expect(langForPath("a/.hidden") == null);
    try std.testing.expect(langForPath("a/json") == null); // a name, not an extension
    try std.testing.expect(langForPath("") == null);
}

test "the server of a language is replaced by FUGON_LSP_ and its name in capitals" {
    try std.testing.expectEqualStrings("FUGON_LSP_ZIG", serverEnvName(.zig));
    try std.testing.expectEqualStrings("FUGON_LSP_C", serverEnvName(.c));
    try std.testing.expectEqualStrings("FUGON_LSP_JSON", serverEnvName(.json));
    try std.testing.expectEqual(table.len, server_env_names.len);
    inline for (std.enums.values(Lang), 0..) |lang, i| {
        if (i < server_env_names.len) try std.testing.expectEqualStrings(serverEnvName(lang), server_env_names[i]);
    }
}

test "the common file names of each language find it" {
    const cases = [_]struct { []const u8, Lang }{
        .{ "README.md", .markdown }, .{ "a/b/notes.markdown", .markdown }, .{ "app.py", .python },       .{ "types.pyi", .python },
        .{ "Program.cs", .c_sharp }, .{ "query.SQL", .sql },               .{ "index.js", .javascript }, .{ "mod.mjs", .javascript },
        .{ "App.jsx", .javascript }, .{ "main.ts", .typescript },          .{ "App.tsx", .tsx },         .{ "index.html", .html },
        .{ "old.htm", .html },       .{ "site.css", .css },                .{ "ci.yml", .yaml },         .{ "ci.yaml", .yaml },
        .{ "Cargo.toml", .toml },    .{ "Cargo.lock", .toml },             .{ "run.sh", .bash },         .{ "x/.bashrc", .bash },
        .{ ".zshrc", .bash },        .{ ".profile", .bash },               .{ "setup.zsh", .bash },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], langForPath(c[0]).?);
    const more = [_]struct { []const u8, Lang }{
        .{ "main.rs", .rust },                 .{ "server.go", .go },   .{ "a.cpp", .cpp },               .{ "a.HPP", .cpp },
        .{ "App.java", .java },                .{ "Main.kt", .kotlin }, .{ "build.gradle.kts", .kotlin }, .{ "Dockerfile", .dockerfile },
        .{ "dir/Containerfile", .dockerfile }, .{ "Makefile", .make },  .{ "rules.mk", .make },           .{ "app.csproj", .xml },
        .{ "logo.svg", .xml },                 .{ "init.lua", .lua },   .{ "index.php", .php },           .{ "app.rb", .ruby },
        .{ "Gemfile", .ruby },                 .{ "Rakefile", .ruby },
    };
    for (more) |c| try std.testing.expectEqual(c[1], langForPath(c[0]).?);
    try std.testing.expectEqual(Lang.c, langForPath("x.h").?); // a header is C: C++ headers are told by their own extensions
    try std.testing.expect(langForPath("CMakeLists.txt") == null); // no grammar yet
}

test "a language by the name a code fence gives it" {
    const cases = [_]struct { []const u8, ?Lang }{
        .{ "python", .python },         .{ "py", .python },             .{ "Python", .python },  .{ "PY", .python },         .{ "python3", .python },
        .{ "js", .javascript },         .{ "javascript", .javascript }, .{ "jsx", .javascript }, .{ "node", .javascript },   .{ "ts", .typescript },
        .{ "typescript", .typescript }, .{ "tsx", .tsx },               .{ "sh", .bash },        .{ "bash", .bash },         .{ "zsh", .bash },
        .{ "shell", .bash },            .{ "shellscript", .bash },      .{ "c++", .cpp },        .{ "cpp", .cpp },           .{ "cs", .c_sharp },
        .{ "csharp", .c_sharp },        .{ "C#", .c_sharp },            .{ "yml", .yaml },       .{ "yaml", .yaml },         .{ "rs", .rust },
        .{ "rust", .rust },             .{ "go", .go },                 .{ "md", .markdown },    .{ "markdown", .markdown }, .{ "html", .html },
        .{ "json", .json },             .{ "zig", .zig },               .{ "c", .c },            .{ "make", .make },         .{ "makefile", .make },
        .{ "dockerfile", .dockerfile }, .{ "toml", .toml },             .{ "sql", .sql },        .{ "css", .css },           .{ "xml", .xml },
        .{ "nosuchlanguage", null },    .{ "", null },                  .{ "3", null },          .{ "{.python}", null },     .{ "python ", null },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], langForName(c[0]));
    var long: [200]u8 = undefined;
    @memset(&long, 'a');
    try std.testing.expectEqual(@as(?Lang, null), langForName(&long));
    var junk: [64]u8 = undefined;
    for (&junk, 0..) |*b, i| b.* = @truncate(i *% 91 +% 3);
    _ = langForName(&junk);
}
