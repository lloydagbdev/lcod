//! The vocabulary of syntax colouring, with no tree-sitter in it: which language a file is, which colour group a query
//! capture belongs to, and what a coloured span is. Ported from the author's zcod, reduced to the
//! languages this build carries and to byte ranges in place of (row, column) positions. The parser is in `syntax.zig`.
const std = @import("std");

/// The languages with a grammar in this build. One more is a dependency in `build.zig.zon`, a line in `build.zig` and a row of `table`.
pub const Lang = enum { zig, c, json, markdown, python, c_sharp, sql, javascript, typescript, tsx, html, css, yaml, toml, bash, rust, go, cpp, java, kotlin, dockerfile, make, xml, lua, php, ruby, swift, haskell, ocaml, ocaml_interface, elixir, proto, nix, powershell, glsl, scss };

/// The Python that runs `debugpy.adapter`, as the platform names it: the first on the `PATH`, so an activated virtual environment's.
const python_program = if (@import("builtin").os.tag == .windows) "python" else "python3";

/// Everything the editor knows about a language, in one place: `langForPath`, the language-server table and the language id the server
/// is told, the environment variables that replace a server, and `--help` all read it.
pub const Info = struct {
    lang: Lang,
    /// The name to show for the language (`C#`, `Shell`, `TypeScript`).
    title: []const u8,
    /// The language id a server is told in `textDocument/didOpen` (`zig`, `csharp`, `typescriptreact`...).
    id: []const u8,
    /// Extensions with their dot, lower case (`.zig`); matched ignoring case.
    extensions: []const []const u8 = &.{},
    /// Whole file names (`build.zig.zon`, `Makefile`, `.bashrc`), matched exactly; a name wins over an extension.
    names: []const []const u8 = &.{},
    /// The command that starts the language's server, or null when it has none. Replaceable with `LCOD_LSP_<NAME>` (`serverEnvName`).
    server: ?[]const []const u8 = null,
    /// How to get the server, one line to copy: a command, or where to read about it (`docs/LANGUAGE_SERVERS.md`); empty for a language with no server.
    hint: []const u8 = "",
    /// The program names a `#!` line may name for this language (`python3`, `bash`): matched against the interpreter's base name with a trailing version
    /// (digits and dots) taken off, so `python3.11` and `lua5.4` are `python` and `lua` (`langForShebang`).
    interpreters: []const []const u8 = &.{},
    /// The debug adapter for the language: its command, or null when the debugger is not wired for it (the adapter's launch request must match the session's: `lldb-dap`'s `program`, `args` and `cwd`; `debugpy` takes the same).
    debugger: ?[]const []const u8 = null,
};

/// One row per `Lang`, in the order of the enum, so `info` is an index.
pub const table = [_]Info{
    .{
        .lang = .zig,
        .title = "Zig",
        .id = "zig",
        .extensions = &.{ ".zig", ".zon" },
        .names = &.{"build.zig.zon"},
        .server = &.{"zls"},
        .hint = "zls: download the release that matches your Zig from https://github.com/zigtools/zls/releases",
        .debugger = &.{"lldb-dap"},
    },
    .{
        .lang = .c,
        .title = "C",
        .id = "c",
        .extensions = &.{ ".c", ".h" },
        .server = &.{"clangd"},
        .hint = "sudo dnf install clang-tools-extra",
        .debugger = &.{"lldb-dap"},
    },
    .{ .lang = .json, .title = "JSON", .id = "json", .extensions = &.{ ".json", ".jsonc" } },
    .{
        .lang = .markdown,
        .title = "Markdown",
        .id = "markdown",
        .extensions = &.{ ".md", ".markdown" },
        .server = &.{ "marksman", "server" },
        .hint = "marksman: download the release binary from https://github.com/artempyanykh/marksman/releases",
    },
    .{
        .lang = .python,
        .title = "Python",
        .id = "python",
        .extensions = &.{ ".py", ".pyi", ".pyw" },
        .server = &.{ "pyright-langserver", "--stdio" },
        .debugger = &.{ python_program, "-m", "debugpy.adapter" },
        .hint = "npm i -g pyright",
        .interpreters = &.{ "python", "pypy" },
    },
    .{
        .lang = .c_sharp,
        .title = "C#",
        .id = "csharp",
        .extensions = &.{ ".cs", ".csx" },
        .server = &.{"csharp-ls"},
        .hint = "dotnet tool install -g csharp-ls",
        .debugger = &.{ "netcoredbg", "--interpreter=vscode" },
    },
    .{ .lang = .sql, .title = "SQL", .id = "sql", .extensions = &.{".sql"} },
    .{
        .lang = .javascript,
        .title = "JavaScript",
        .id = "javascript",
        .extensions = &.{ ".js", ".mjs", ".cjs", ".jsx" },
        .server = &.{ "typescript-language-server", "--stdio" },
        .hint = "npm i -g typescript-language-server typescript",
        .interpreters = &.{ "node", "nodejs", "deno", "bun" },
    },
    .{
        .lang = .typescript,
        .title = "TypeScript",
        .id = "typescript",
        .extensions = &.{ ".ts", ".mts", ".cts" },
        .server = &.{ "typescript-language-server", "--stdio" },
        .hint = "npm i -g typescript-language-server typescript",
    },
    .{
        .lang = .tsx,
        .title = "TSX",
        .id = "typescriptreact",
        .extensions = &.{".tsx"},
        .server = &.{ "typescript-language-server", "--stdio" },
        .hint = "npm i -g typescript-language-server typescript",
    },
    .{
        .lang = .html,
        .title = "HTML",
        .id = "html",
        .extensions = &.{ ".html", ".htm" },
        .server = &.{ "vscode-html-language-server", "--stdio" },
        .hint = "npm i -g vscode-langservers-extracted",
    },
    .{
        .lang = .css,
        .title = "CSS",
        .id = "css",
        .extensions = &.{".css"},
        .server = &.{ "vscode-css-language-server", "--stdio" },
        .hint = "npm i -g vscode-langservers-extracted",
    },
    .{
        .lang = .yaml,
        .title = "YAML",
        .id = "yaml",
        .extensions = &.{ ".yml", ".yaml" },
        .server = &.{ "yaml-language-server", "--stdio" },
        .hint = "npm i -g yaml-language-server",
    },
    .{
        .lang = .toml,
        .title = "TOML",
        .id = "toml",
        .extensions = &.{".toml"},
        .names = &.{"Cargo.lock"},
        .server = &.{ "taplo", "lsp", "stdio" },
        .hint = "npm i -g @taplo/cli",
    },
    .{
        .lang = .bash,
        .title = "Shell",
        .id = "shellscript",
        .extensions = &.{ ".sh", ".bash", ".zsh" },
        .names = &.{ ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".bash_aliases", ".profile", ".zshrc", ".zshenv", ".zprofile", ".zlogin" },
        .server = &.{ "bash-language-server", "start" },
        .hint = "npm i -g bash-language-server",
        .interpreters = &.{ "sh", "bash", "zsh", "dash", "ksh", "ash" },
    },
    .{
        .lang = .rust,
        .title = "Rust",
        .id = "rust",
        .extensions = &.{".rs"},
        .server = &.{"rust-analyzer"},
        .hint = "rustup component add rust-analyzer",
        .debugger = &.{"lldb-dap"},
    },
    .{
        .lang = .go,
        .title = "Go",
        .id = "go",
        .extensions = &.{".go"},
        .server = &.{"gopls"},
        .hint = "sudo dnf install gopls",
    },
    .{
        .lang = .cpp,
        .title = "C++",
        .id = "cpp",
        .extensions = &.{ ".cpp", ".cc", ".cxx", ".hpp", ".hh", ".hxx", ".ipp", ".tpp", ".inl" },
        .server = &.{"clangd"},
        .hint = "sudo dnf install clang-tools-extra",
        .debugger = &.{"lldb-dap"},
    },
    .{
        .lang = .java,
        .title = "Java",
        .id = "java",
        .extensions = &.{".java"},
        // Without the property jdtls writes .project, .classpath and .settings/ into the root of the user's project.
        .server = &.{ "jdtls", "--jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false" },
        .hint = "jdtls: see docs/LANGUAGE_SERVERS.md",
    },
    .{
        .lang = .kotlin,
        .title = "Kotlin",
        .id = "kotlin",
        .extensions = &.{ ".kt", ".kts" },
        .server = &.{"kotlin-language-server"},
        .hint = "kotlin-language-server: see docs/LANGUAGE_SERVERS.md",
    },
    .{
        .lang = .dockerfile,
        .title = "Dockerfile",
        .id = "dockerfile",
        .extensions = &.{".dockerfile"},
        .names = &.{ "Dockerfile", "Containerfile" },
        .server = &.{ "docker-langserver", "--stdio" },
        .hint = "npm i -g dockerfile-language-server-nodejs",
    },
    .{ .lang = .make, .title = "Makefile", .id = "makefile", .extensions = &.{ ".mk", ".mak" }, .names = &.{ "Makefile", "makefile", "GNUmakefile" } },
    .{
        .lang = .xml,
        .title = "XML",
        .id = "xml",
        .extensions = &.{ ".xml", ".csproj", ".fsproj", ".vbproj", ".props", ".targets", ".svg", ".xaml", ".xsl", ".xslt", ".plist", ".resx", ".nuspec" },
        .server = &.{"lemminx"},
        .hint = "lemminx: see docs/LANGUAGE_SERVERS.md",
    },
    .{
        .lang = .lua,
        .title = "Lua",
        .id = "lua",
        .extensions = &.{".lua"},
        .server = &.{"lua-language-server"},
        .hint = "lua-language-server: see docs/LANGUAGE_SERVERS.md",
        .interpreters = &.{ "lua", "luajit" },
    },
    .{
        .lang = .php,
        .title = "PHP",
        .id = "php",
        .extensions = &.{ ".php", ".phtml" },
        .server = &.{ "intelephense", "--stdio" },
        .hint = "npm i -g intelephense",
        .interpreters = &.{"php"},
    },
    .{
        .lang = .ruby,
        .title = "Ruby",
        .id = "ruby",
        .extensions = &.{ ".rb", ".rake", ".gemspec" },
        .names = &.{ "Gemfile", "Rakefile" },
        .server = &.{ "solargraph", "stdio" },
        .hint = "gem install solargraph",
        .interpreters = &.{"ruby"},
    },
    .{
        .lang = .swift,
        .title = "Swift",
        .id = "swift",
        .extensions = &.{".swift"},
        .server = &.{"sourcekit-lsp"},
        .hint = "sourcekit-lsp ships with the Swift toolchain: https://www.swift.org/install/linux/",
    },
    .{
        .lang = .haskell,
        .title = "Haskell",
        .id = "haskell",
        .extensions = &.{ ".hs", ".lhs" },
        .server = &.{ "haskell-language-server-wrapper", "--lsp" },
        .hint = "ghcup install hls",
    },
    .{
        .lang = .ocaml,
        .title = "OCaml",
        .id = "ocaml",
        .extensions = &.{".ml"},
        .server = &.{"ocamllsp"},
        .hint = "opam install ocaml-lsp-server",
    },
    .{
        .lang = .ocaml_interface,
        .title = "OCaml interface",
        .id = "ocaml",
        .extensions = &.{".mli"},
        .server = &.{"ocamllsp"},
        .hint = "opam install ocaml-lsp-server",
    },
    .{
        .lang = .elixir,
        .title = "Elixir",
        .id = "elixir",
        .extensions = &.{ ".ex", ".exs" },
        .server = &.{"elixir-ls"},
        .hint = "elixir-ls: see docs/LANGUAGE_SERVERS.md",
    },
    .{
        .lang = .proto,
        .title = "Protocol Buffers",
        .id = "proto",
        .extensions = &.{".proto"},
        .server = &.{"protols"},
        .hint = "cargo install protols",
    },
    .{
        .lang = .nix,
        .title = "Nix",
        .id = "nix",
        .extensions = &.{".nix"},
        .server = &.{"nil"},
        .hint = "nix profile install nixpkgs#nil (or see docs/LANGUAGE_SERVERS.md)",
    },
    .{
        .lang = .powershell,
        .title = "PowerShell",
        .id = "powershell",
        .extensions = &.{ ".ps1", ".psm1", ".psd1" },
    },
    .{
        .lang = .glsl,
        .title = "GLSL",
        .id = "glsl",
        .extensions = &.{ ".glsl", ".vert", ".frag", ".comp" },
    },
    .{
        .lang = .scss,
        .title = "SCSS",
        .id = "scss",
        .extensions = &.{".scss"},
        .server = &.{ "some-sass-language-server", "--stdio" },
        .hint = "npm i -g some-sass-language-server",
    },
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

/// The language a `#!` line names, or null. `line` is the first line of a file (a trailing `\r` or `\n` and anything after one is ignored; any bytes are fine). The line must
/// start with `#!`; blanks may follow it. The interpreter is the first word's base name, except that `env` takes the first word after it that is not an option (starts with `-`,
/// `-S` and its like) or an assignment (`NAME=value`): `#!/usr/bin/env -S python3 -u` is python. A trailing version of the name (digits and dots: `python3.11`, `lua5.4`) is taken off
/// before it is looked up in the table's `interpreters`. An interpreter that no language lists, `#!` alone and `env` alone are null.
pub fn langForShebang(line: []const u8) ?Lang {
    // only the first line counts, and a line ending is not part of it
    const end = std.mem.indexOfAny(u8, line, "\r\n") orelse line.len;
    const text = line[0..end];
    if (!std.mem.startsWith(u8, text, "#!")) return null;
    var rest = text[2..];
    const word = nextWord(&rest) orelse return null;
    var name = withoutVersion(std.fs.path.basename(word));
    if (std.mem.eql(u8, name, "env")) {
        // env skips its options (-S and its like) and assignments (NAME=value) to find the program
        const found = while (nextWord(&rest)) |candidate| {
            if (candidate[0] == '-' or isAssignment(candidate)) continue;
            break candidate;
        } else return null;
        name = withoutVersion(std.fs.path.basename(found));
    }
    if (name.len == 0) return null;
    for (table) |row| {
        for (row.interpreters) |interpreter| {
            if (std.mem.eql(u8, interpreter, name)) return row.lang;
        }
    }
    return null;
}

/// The next word of `rest` (a run of bytes that are not blanks), and `rest` moves past it. A blank is a space or a tab: a `#!` line is over
/// at the first newline, which the caller has already cut.
fn nextWord(rest: *[]const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < rest.*.len and isBlank(rest.*[i])) i += 1;
    if (i == rest.*.len) {
        rest.* = rest.*[i..];
        return null;
    }
    var j = i;
    while (j < rest.*.len and !isBlank(rest.*[j])) j += 1;
    const word = rest.*[i..j];
    rest.* = rest.*[j..];
    return word;
}

fn isBlank(b: u8) bool {
    return b == ' ' or b == '\t';
}

/// Whether a word is an assignment (`NAME=value`): an `=` with a non-empty name before it.
fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    return eq > 0;
}

/// `name` without a trailing version: the digits and dots at its end (`python3.11` is `python`, `lua5.4` is `lua`).
fn withoutVersion(name: []const u8) []const u8 {
    var end = name.len;
    while (end > 0 and (std.ascii.isDigit(name[end - 1]) or name[end - 1] == '.')) end -= 1;
    return name[0..end];
}

/// The language of a file: `langForPath(path)` when it has one; else, when the file's name has no extension at all (`deploy`, `configure`, `.envrc`: a name with an extension that
/// says nothing, like `notes.txt`, is plain text), `langForShebang(first_line)`. `first_line` is the file's first line, or its start (the function stops at the first newline).
pub fn langFor(path: []const u8, first_line: []const u8) ?Lang {
    if (langForPath(path)) |lang| return lang;
    const base = std.fs.path.basename(path);
    if (base.len == 0 or std.fs.path.extension(base).len != 0) return null;
    return langForShebang(first_line);
}

/// The environment variable that replaces the server of a language: `LCOD_LSP_` and the language's name in capitals (`LCOD_LSP_ZIG`,
/// `LCOD_LSP_C_SHARP`). A string known at compile time.
pub fn serverEnvName(comptime lang: Lang) []const u8 {
    const name = comptime blk: {
        var upper: [@tagName(lang).len]u8 = undefined;
        for (@tagName(lang), 0..) |ch, i| upper[i] = std.ascii.toUpper(ch);
        break :blk upper;
    };
    return std.fmt.comptimePrint("LCOD_LSP_{s}", .{name});
}

/// `serverEnvName` of every language, for `--help` and for `Runtime.configureServers`.
pub const server_env_names: []const []const u8 = blk: {
    var names: [table.len][]const u8 = undefined;
    for (table, 0..) |row, i| names[i] = serverEnvName(row.lang);
    const final = names;
    break :blk &final;
};

/// The language for a file name, or null (plain text): an exact whole name first, then the extension. Names are matched
/// exactly (case included) and extensions ignoring case. A path that ends in a separator names a folder, not a file of a
/// language, so it is null.
pub fn langForPath(path: []const u8) ?Lang {
    if (path.len > 0 and std.fs.path.isSep(path[path.len - 1])) return null;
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
    // `tag.attribute` names an attribute (a type), `tag.delimiter` its brackets (punctuation); plain `tag` and
    // `tag.builtin` are the element name, a keyword. Both must be read before the `tag` prefix below.
    if (sw(u8, name, "tag.attribute")) return .type;
    if (sw(u8, name, "tag.delimiter")) return .punctuation;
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

test "the server of a language is replaced by LCOD_LSP_ and its name in capitals" {
    try std.testing.expectEqualStrings("LCOD_LSP_ZIG", serverEnvName(.zig));
    try std.testing.expectEqualStrings("LCOD_LSP_C", serverEnvName(.c));
    try std.testing.expectEqualStrings("LCOD_LSP_JSON", serverEnvName(.json));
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
    const third = [_]struct { []const u8, Lang }{
        .{ "main.swift", .swift }, .{ "Main.hs", .haskell },       .{ "Main.lhs", .haskell },
        .{ "a.ml", .ocaml },       .{ "a.mli", .ocaml_interface }, .{ "a.ex", .elixir },
        .{ "test.exs", .elixir },  .{ "a.proto", .proto },         .{ "default.nix", .nix },
        .{ "a.ps1", .powershell }, .{ "a.psm1", .powershell },     .{ "a.psd1", .powershell },
        .{ "a.glsl", .glsl },      .{ "a.vert", .glsl },           .{ "a.frag", .glsl },
        .{ "a.comp", .glsl },      .{ "a.scss", .scss },
    };
    for (third) |c| try std.testing.expectEqual(c[1], langForPath(c[0]).?);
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

test "every language has a title; a language with a server has a hint on how to get it, one without has none" {
    for (table, 0..) |row, i| {
        try std.testing.expect(row.title.len > 0);
        for (table[i + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, row.title, other.title));
        if (row.server != null) {
            try std.testing.expect(row.hint.len > 0);
            try std.testing.expect(std.mem.indexOfScalar(u8, row.hint, '\n') == null); // one line, to copy
        } else {
            try std.testing.expectEqual(@as(usize, 0), row.hint.len);
        }
    }
    try std.testing.expectEqualStrings("C#", info(.c_sharp).title);
    try std.testing.expectEqualStrings("Shell", info(.bash).title);
    try std.testing.expectEqualStrings("npm i -g pyright", info(.python).hint);
}

test "a #! line names the language: the interpreter, through env and its options, with a version taken off" {
    const cases = [_]struct { []const u8, ?Lang }{
        .{ "#!/bin/sh", .bash },
        .{ "#!/bin/bash -e", .bash },
        .{ "#!/usr/bin/env bash", .bash },
        .{ "#!/usr/bin/env zsh\n", .bash },
        .{ "#!/usr/bin/env -S python3 -u", .python },
        .{ "#!/usr/bin/env FOO=1 python3", .python },
        .{ "#!/usr/bin/python3.11", .python },
        .{ "#! /usr/bin/ruby", .ruby },
        .{ "#!/usr/bin/env node", .javascript },
        .{ "#!/usr/bin/env lua5.4", .lua },
        .{ "#!/usr/bin/php\r\n", .php },
        .{ "#!/bin/sh\nimport os", .bash }, // only the first line counts
        .{ "#!/usr/bin/perl", null },
        .{ "#!/usr/bin/env", null },
        .{ "#!/usr/bin/env -S", null },
        .{ "#!", null },
        .{ "#", null },
        .{ "", null },
        .{ "bash", null },
        .{ " #!/bin/sh", null }, // not at the start
        .{ "#!/", null },
        .{ "#!////", null },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], langForShebang(c[0]));
    // any bytes in, no panic out
    var junk: [300]u8 = undefined;
    for (&junk, 0..) |*b, i| b.* = @truncate(i *% 37 +% 11);
    _ = langForShebang(&junk);
    var long: [10_000]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = if (i % 2 == 0) '/' else 'x';
    long[0] = '#';
    long[1] = '!';
    _ = langForShebang(&long);
    var opts: [12_000]u8 = undefined;
    for (&opts, 0..) |*b, i| b.* = if (i % 4 == 3) ' ' else if (i % 4 == 0) '-' else 'S';
    @memcpy(opts[0..15], "#!/usr/bin/env ");
    _ = langForShebang(&opts);
}

test "langFor: the name first; a shebang only for a name with no extension" {
    try std.testing.expectEqual(@as(?Lang, .python), langFor("a.py", "#!/bin/sh")); // the name wins
    try std.testing.expectEqual(@as(?Lang, .bash), langFor("deploy", "#!/usr/bin/env bash"));
    try std.testing.expectEqual(@as(?Lang, .bash), langFor("bin/deploy", "#!/bin/sh"));
    try std.testing.expectEqual(@as(?Lang, .bash), langFor(".envrc", "#!/bin/sh"));
    try std.testing.expectEqual(@as(?Lang, null), langFor("notes.txt", "#!/bin/sh")); // an extension that says nothing is plain text
    try std.testing.expectEqual(@as(?Lang, null), langFor("deploy", "echo hi"));
    try std.testing.expectEqual(@as(?Lang, .make), langFor("Makefile", "#!/bin/sh")); // a name of the table
    try std.testing.expectEqual(@as(?Lang, null), langFor("", ""));
}

test "the interpreters of the table: lower case, no version, no two languages claim one" {
    for (table, 0..) |row, i| {
        for (row.interpreters) |n| {
            try std.testing.expect(n.len > 0);
            for (n) |ch| try std.testing.expect(!std.ascii.isUpper(ch) and ch != '.');
            for (table[i + 1 ..]) |other| for (other.interpreters) |m| try std.testing.expect(!std.mem.eql(u8, n, m));
        }
    }
}

test "an attribute of a tag is a type, its delimiters are punctuation, and a plain tag is still a keyword" {
    try std.testing.expectEqual(@as(?Group, .keyword), groupOf("tag"));
    try std.testing.expectEqual(@as(?Group, .keyword), groupOf("tag.builtin"));
    try std.testing.expectEqual(@as(?Group, .type), groupOf("tag.attribute"));
    try std.testing.expectEqual(@as(?Group, .punctuation), groupOf("tag.delimiter"));
    try std.testing.expectEqual(@as(?Group, .type), groupOf("attribute"));
}

test "a path that ends in a separator is a folder, not a file of a language; names are matched exactly, extensions ignoring case" {
    try std.testing.expect(langForPath("dir.json/") == null);
    try std.testing.expect(langForPath("a/b/x.zig/") == null);
    try std.testing.expectEqual(@as(?Lang, .json), langForPath("dir/x.json"));
    try std.testing.expectEqual(@as(?Lang, .toml), langForPath("Cargo.lock"));
    try std.testing.expect(langForPath("cargo.lock") == null); // a whole name is case-sensitive
    try std.testing.expectEqual(@as(?Lang, .json), langForPath("X.JSON")); // an extension is not
}

test "jdtls is told not to write its Eclipse project files into the project" {
    const server = info(.java).server.?;
    try std.testing.expectEqualStrings("jdtls", server[0]);
    try std.testing.expectEqualStrings("--jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false", server[server.len - 1]);
}

test "the languages with a debugger are the native ones, C# and Python, each with its adapter" {
    const native = [_]Lang{ .zig, .c, .cpp, .rust };
    for (table) |row| {
        var is_native = false;
        for (native) |n| is_native = is_native or n == row.lang;
        if (is_native) {
            try std.testing.expectEqualStrings("lldb-dap", row.debugger.?[0]);
        } else if (row.lang == .c_sharp) {
            try std.testing.expectEqualStrings("netcoredbg", row.debugger.?[0]);
            try std.testing.expectEqualStrings("--interpreter=vscode", row.debugger.?[1]);
        } else if (row.lang == .python) {
            try std.testing.expectEqualStrings(python_program, row.debugger.?[0]);
            try std.testing.expectEqualStrings("-m", row.debugger.?[1]);
            try std.testing.expectEqualStrings("debugpy.adapter", row.debugger.?[2]);
        } else {
            try std.testing.expect(row.debugger == null);
        }
    }
}
