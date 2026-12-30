const std = @import("std");

/// The package manifest, so the editors and the installed files all carry the one version it declares.
const manifest = @import("build.zig.zon");

/// The C flags the tree-sitter runtime and the grammars are built with.
const c_flags: []const []const u8 = &.{ "-std=c11", "-D_DEFAULT_SOURCE", "-fno-sanitize=undefined" };

/// The version the editors print and the release installs: a pre-release of one or two letters is written tight
/// ("0.0.1-a" is "0.0.1a", "0.0.1-ab" is "0.0.1ab"), so it reads as a release; any other version is shown as it is in the manifest.
fn displayVersion(b: *std.Build, version: []const u8) []const u8 {
    const parsed = std.SemanticVersion.parse(version) catch return version;
    const pre = parsed.pre orelse return version;
    if (pre.len == 0 or pre.len > 2 or parsed.build != null) return version;
    for (pre) |c| if (!std.ascii.isAlphabetic(c)) return version;
    return std.fmt.allocPrint(b.graph.arena, "{d}.{d}.{d}{s}", .{ parsed.major, parsed.minor, parsed.patch, pre }) catch @panic("OOM");
}

/// Whether `sub_path` (relative to the build root) exists now: the install skips a document another task may add.
fn fileExists(b: *std.Build, sub_path: []const u8) bool {
    const full = b.root.joinString(b.graph.arena, sub_path) catch @panic("OOM");
    std.Io.Dir.cwd().access(b.graph.io, full, .{}) catch return false;
    return true;
}

/// Installs a document at the repository root (or `docs/`) into `<prefix>/share/doc/lcod/`, keeping its name.
fn installDoc(b: *std.Build, sub_path: []const u8) void {
    b.installFile(sub_path, b.pathJoin(&.{ "share/doc/lcod", std.fs.path.basename(sub_path) }));
}

/// One file of a language's highlight query: the package it comes from (a grammar often reuses another's query files) and the
/// path inside it.
const Query = struct {
    dep: []const u8,
    path: []const u8 = "queries/highlights.scm",
};

/// A pinned grammar dependency: the language tag (a `Lang` in `syntax/highlight.zig`), the package in build.zig.zon, where its
/// parser and optional scanner are inside it, and its highlight query files in order. The C entry point is
/// `tree_sitter_<tag>`; query file `n` reaches `syntax.zig` as the embedded file `q_<tag>_<n>`.
const Grammar = struct {
    lang: []const u8,
    dep: []const u8,
    /// The directory in the package that holds `parser.c` (and `scanner.c`); the package root when empty.
    src: []const u8 = "src",
    scanner: bool = false,
    /// Empty: the package's own `queries/highlights.scm`. Several files only where a language joins them.
    queries: []const Query = &.{},
};

/// A grammar that is not a file language: one that only lives inside another, like Markdown's inline grammar. It has no
/// extension, no language id and no server, so it is not a `Lang`; its C entry point is `tree_sitter_<name>` (the inline
/// scanner's symbols are `tree_sitter_markdown_inline_*`, so they do not clash with the block grammar's) and query file `n`
/// reaches `syntax.zig` as the embedded file `qi_<name>_<n>`.
const InternalGrammar = struct {
    name: []const u8,
    dep: []const u8,
    src: []const u8 = "src",
    scanner: bool = false,
    queries: []const Query = &.{},
};

/// One injection query to embed: where a file language holds another language (a Markdown fence or inline text, an HTML
/// `<script>` or `<style>`). Only Markdown and HTML for now: the injection queries of the other packages inject a language
/// into a comment or a string (JSDoc, regular expressions, tagged templates), which is not a language *inside* a file in the
/// sense this build's colouring uses (their spans would sit inside the host's own comment/string spans).
const Injection = struct { lang: []const u8, dep: []const u8, path: []const u8 };

const injections = [_]Injection{
    .{ .lang = "markdown", .dep = "ts_markdown", .path = "tree-sitter-markdown/queries/injections.scm" },
    .{ .lang = "html", .dep = "ts_html", .path = "queries/injections.scm" },
};

/// The grammars that exist only to be injected into a file language (see `InternalGrammar`).
const internal_grammars = [_]InternalGrammar{
    // Markdown's inline text: paragraphs, code spans, links, emphasis. It is a second grammar in the markdown package.
    .{
        .name = "markdown_inline",
        .dep = "ts_markdown",
        .src = "tree-sitter-markdown-inline/src",
        .scanner = true,
        .queries = &.{.{ .dep = "ts_markdown", .path = "tree-sitter-markdown-inline/queries/highlights.scm" }},
    },
};

/// The languages this build highlights. One more is a dependency in build.zig.zon, a row here and in `syntax/highlight.zig`
/// (zcod, which this was ported from, carries eighteen).
const grammars = [_]Grammar{
    .{ .lang = "zig", .dep = "ts_zig" },
    .{ .lang = "c", .dep = "ts_c" },
    .{ .lang = "json", .dep = "ts_json" },
    // the block grammar; the package's inline grammar is in `internal_grammars`, not among the file languages
    .{
        .lang = "markdown",
        .dep = "ts_markdown",
        .src = "tree-sitter-markdown/src",
        .scanner = true,
        .queries = &.{.{ .dep = "ts_markdown", .path = "tree-sitter-markdown/queries/highlights.scm" }},
    },
    .{ .lang = "python", .dep = "ts_python", .scanner = true },
    .{ .lang = "c_sharp", .dep = "ts_c_sharp", .scanner = true },
    .{ .lang = "sql", .dep = "ts_sql", .scanner = true },
    // JSX is a second query file, and the parameters a third (JavaScript's own query does not colour them). TypeScript
    // keeps its grammar at `typescript/`, TSX at `tsx/`, and both reuse JavaScript's query; their own query already
    // colours parameters (`required_parameter` and `optional_parameter`), so `highlights-params.scm` would only duplicate
    // those captures there.
    .{
        .lang = "javascript",
        .dep = "ts_javascript",
        .scanner = true,
        .queries = &.{
            .{ .dep = "ts_javascript" },
            .{ .dep = "ts_javascript", .path = "queries/highlights-jsx.scm" },
            .{ .dep = "ts_javascript", .path = "queries/highlights-params.scm" },
        },
    },
    .{
        .lang = "typescript",
        .dep = "ts_typescript",
        .src = "typescript/src",
        .scanner = true,
        .queries = &.{ .{ .dep = "ts_javascript" }, .{ .dep = "ts_typescript" } },
    },
    .{
        .lang = "tsx",
        .dep = "ts_typescript",
        .src = "tsx/src",
        .scanner = true,
        .queries = &.{
            .{ .dep = "ts_javascript" },
            .{ .dep = "ts_javascript", .path = "queries/highlights-jsx.scm" },
            .{ .dep = "ts_typescript" },
        },
    },
    .{ .lang = "html", .dep = "ts_html", .scanner = true },
    .{ .lang = "css", .dep = "ts_css", .scanner = true },
    .{ .lang = "yaml", .dep = "ts_yaml", .scanner = true },
    .{ .lang = "toml", .dep = "ts_toml", .scanner = true },
    .{ .lang = "bash", .dep = "ts_bash", .scanner = true },
    .{ .lang = "rust", .dep = "ts_rust", .scanner = true },
    .{ .lang = "go", .dep = "ts_go" },
    // C++ adds to C's query: C's first, then its own
    .{
        .lang = "cpp",
        .dep = "ts_cpp",
        .scanner = true,
        .queries = &.{ .{ .dep = "ts_c" }, .{ .dep = "ts_cpp" } },
    },
    .{ .lang = "java", .dep = "ts_java" },
    .{ .lang = "kotlin", .dep = "ts_kotlin", .scanner = true },
    .{ .lang = "dockerfile", .dep = "ts_dockerfile", .scanner = true },
    .{ .lang = "make", .dep = "ts_make" },
    // the package holds the XML and DTD grammars: the XML one, whose query is under queries/xml/
    .{
        .lang = "xml",
        .dep = "ts_xml",
        .src = "xml/src",
        .scanner = true,
        .queries = &.{.{ .dep = "ts_xml", .path = "queries/xml/highlights.scm" }},
    },
    .{ .lang = "lua", .dep = "ts_lua", .scanner = true },
    // the package holds php/ and php_only/: the first, whose query is at the package root
    .{ .lang = "php", .dep = "ts_php", .src = "php/src", .scanner = true },
    .{ .lang = "ruby", .dep = "ts_ruby", .scanner = true },
    .{ .lang = "swift", .dep = "ts_swift", .scanner = true },
    // Haskell's scanner is in `src/` next to its parser, and its query is the package's own
    .{ .lang = "haskell", .dep = "ts_haskell", .scanner = true },
    // the package holds three grammars: OCaml at `grammars/ocaml/`, its interface at `grammars/interface/`
    .{ .lang = "ocaml", .dep = "ts_ocaml", .src = "grammars/ocaml/src", .scanner = true },
    .{ .lang = "ocaml_interface", .dep = "ts_ocaml", .src = "grammars/interface/src", .scanner = true },
    .{ .lang = "elixir", .dep = "ts_elixir", .scanner = true },
    .{ .lang = "proto", .dep = "ts_proto" },
    .{ .lang = "nix", .dep = "ts_nix", .scanner = true },
    .{ .lang = "powershell", .dep = "ts_powershell", .scanner = true },
    .{ .lang = "glsl", .dep = "ts_glsl" },
    // the SCSS query only adds to CSS's (nvim-treesitter writes `; inherits: css`; this loader has no such line): CSS's first, then its own
    .{ .lang = "scss", .dep = "ts_scss", .scanner = true, .queries = &.{ .{ .dep = "ts_css" }, .{ .dep = "ts_scss" } } },
};

/// The query files of a grammar: its own list, or the one file every other grammar has.
fn queryFiles(comptime g: Grammar) []const Query {
    return if (g.queries.len > 0) g.queries else &.{.{ .dep = g.dep }};
}

/// The same for a grammar that is only injected.
fn internalQueryFiles(comptime g: InternalGrammar) []const Query {
    return if (g.queries.len > 0) g.queries else &.{.{ .dep = g.dep }};
}

/// The Zig source the syntax module imports as `queries`: which embedded file holds each language's query files, in order,
/// the internal grammars' highlight queries, and the injection queries. Generated from `grammars`,
/// `internal_grammars` and `injections`, so a new language needs no line in `syntax.zig`.
fn queryNames(b: *std.Build) std.Build.LazyPath {
    const gpa = b.graph.arena;
    var src: std.ArrayList(u8) = .empty;
    const add = struct {
        fn f(list: *std.ArrayList(u8), a: std.mem.Allocator, text: []const u8) void {
            list.appendSlice(a, text) catch @panic("OOM");
        }
    }.f;
    add(&src, gpa, "//! Generated by build.zig from `grammars`, `internal_grammars` and `injections`: the embedded query files of\n");
    add(&src, gpa, "//! each language, in order.\n\n");
    add(&src, gpa, "pub fn names(comptime lang: []const u8) []const []const u8 {\n");
    add(&src, gpa, "    const std = @import(\"std\");\n");
    inline for (grammars) |g| {
        add(&src, gpa, b.fmt("    if (std.mem.eql(u8, lang, \"{s}\")) return &.{{\n", .{g.lang}));
        for (comptime queryFiles(g), 0..) |_, i| add(&src, gpa, b.fmt("        \"q_{s}_{d}\",\n", .{ g.lang, i }));
        add(&src, gpa, "    };\n");
    }
    add(&src, gpa, "    @compileError(\"no highlight query files for language \" ++ lang);\n}\n\n");
    add(&src, gpa, "/// The highlight query files of a grammar that is only injected (`markdown_inline`), not a file language.\n");
    add(&src, gpa, "pub fn internal(comptime name: []const u8) []const []const u8 {\n");
    add(&src, gpa, "    const std = @import(\"std\");\n");
    inline for (internal_grammars) |g| {
        add(&src, gpa, b.fmt("    if (std.mem.eql(u8, name, \"{s}\")) return &.{{\n", .{g.name}));
        for (comptime internalQueryFiles(g), 0..) |_, i| add(&src, gpa, b.fmt("        \"qi_{s}_{d}\",\n", .{ g.name, i }));
        add(&src, gpa, "    };\n");
    }
    add(&src, gpa, "    @compileError(\"no highlight query files for internal grammar \" ++ name);\n}\n\n");
    add(&src, gpa, "/// The injection query files of a file language, or none when it cannot hold another language.\n");
    add(&src, gpa, "pub fn injectionNames(comptime lang: []const u8) []const []const u8 {\n");
    add(&src, gpa, "    const std = @import(\"std\");\n");
    inline for (grammars) |g| {
        add(&src, gpa, b.fmt("    if (std.mem.eql(u8, lang, \"{s}\")) return &.{{\n", .{g.lang}));
        inline for (injections, 0..) |q, i| {
            if (comptime std.mem.eql(u8, q.lang, g.lang)) add(&src, gpa, b.fmt("        \"qinj_{d}\",\n", .{i}));
        }
        add(&src, gpa, "    };\n");
    }
    add(&src, gpa, "    @compileError(\"no grammar for language \" ++ lang);\n}\n");
    return b.addWriteFiles().add("query_names.zig", src.items);
}

/// Checks that the names of the anonymous query imports are all distinct. The names are generated from `grammars`,
/// `internal_grammars` and `injections` (`q_<tag>_<n>`, `qi_<name>_<n>`, `qinj_<n>`); two equal names would make the
/// build silently attach the last import to both languages. With today's tables they cannot collide: the three prefixes
/// differ, no language or internal grammar is listed twice, and no row has two query files at one index. It is checked
/// anyway, because adding a row is one line and the collision would only show as a query compiled against the wrong
/// grammar.
fn checkQueryImportNames(b: *std.Build) void {
    const arena = b.graph.arena;
    var seen: std.StringHashMap([]const u8) = .init(arena);
    const check = struct {
        fn f(map: *std.StringHashMap([]const u8), b2: *std.Build, name: []const u8, what: []const u8) void {
            const got = map.getOrPut(name) catch @panic("OOM");
            if (got.found_existing) @panic(b2.fmt("two query imports are named \"{s}\": {s} and {s}", .{ name, got.value_ptr.*, what }));
            got.value_ptr.* = what;
        }
    }.f;
    inline for (grammars) |g| {
        inline for (comptime queryFiles(g), 0..) |_, i| {
            check(&seen, b, b.fmt("q_{s}_{d}", .{ g.lang, i }), b.fmt("language \"{s}\" query file {d}", .{ g.lang, i }));
        }
    }
    inline for (internal_grammars) |g| {
        inline for (comptime internalQueryFiles(g), 0..) |_, i| {
            check(&seen, b, b.fmt("qi_{s}_{d}", .{ g.name, i }), b.fmt("internal grammar \"{s}\" query file {d}", .{ g.name, i }));
        }
    }
    inline for (injections, 0..) |_, i| {
        check(&seen, b, b.fmt("qinj_{d}", .{i}), b.fmt("injection query {d}", .{i}));
    }
}

/// The tree-sitter runtime (vendored: its own build.zig does not build here) and the grammars, as a module that has the C in it.
/// Only the editor module imports it.
fn createSyntax(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    checkQueryImportNames(b);
    const m = b.addModule("syntax", .{
        .root_source_file = b.path("src/syntax/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // the runtime's header as a translated module (`@cImport` is gone in Zig 0.17)
    const ts_c = b.addTranslateC(.{
        .root_source_file = b.path("vendor/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    m.addImport("ts_c", ts_c.createModule());
    m.addIncludePath(b.path("vendor/tree-sitter/lib/include"));
    m.addIncludePath(b.path("vendor/tree-sitter/lib/src"));
    m.addCSourceFile(.{ .file = b.path("vendor/tree-sitter/lib/src/lib.c"), .flags = c_flags });
    // a few scanners include tree_sitter/parser.h: one copy of the header, from the runtime's version of the grammars
    m.addIncludePath(b.path("vendor/grammars/include"));
    inline for (grammars) |g| {
        const pkg = b.dependency(g.dep, .{});
        // a grammar that ships `tree_sitter/array.h` (php does, its common scanner includes it) finds it next to its sources
        m.addIncludePath(pkg.path(g.src));
        m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "parser.c" })), .flags = c_flags });
        if (g.scanner) m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "scanner.c" })), .flags = c_flags });
        inline for (comptime queryFiles(g), 0..) |q, i| {
            m.addAnonymousImport(b.fmt("q_{s}_{d}", .{ g.lang, i }), .{
                .root_source_file = b.dependency(q.dep, .{}).path(q.path),
            });
        }
    }
    // the grammars that are only injected: their own parser and scanner, and their highlight query
    inline for (internal_grammars) |g| {
        const pkg = b.dependency(g.dep, .{});
        m.addIncludePath(pkg.path(g.src));
        m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "parser.c" })), .flags = c_flags });
        if (g.scanner) m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "scanner.c" })), .flags = c_flags });
        inline for (comptime internalQueryFiles(g), 0..) |q, i| {
            m.addAnonymousImport(b.fmt("qi_{s}_{d}", .{ g.name, i }), .{
                .root_source_file = b.dependency(q.dep, .{}).path(q.path),
            });
        }
    }
    // the injection queries: where a language holds another (named by their index in `injections`, which the generated
    // `queries` module knows)
    inline for (injections, 0..) |q, i| {
        m.addAnonymousImport(b.fmt("qinj_{d}", .{i}), .{
            .root_source_file = b.dependency(q.dep, .{}).path(q.path),
        });
    }
    // which embedded query file belongs to which language, generated from the same table
    m.addImport("queries", b.createModule(.{
        .root_source_file = queryNames(b),
        .target = target,
        .optimize = optimize,
    }));
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // `-Ddesktop=false` leaves the desktop editor (and its window-system development libraries) out of the install, for a
    // machine without a GUI stack; `zig build run-desktop` and `zig build check` still compile it.
    const with_desktop = b.option(bool, "desktop", "Build and install the desktop editor (default true)") orelse true;
    // `-Dterminal=false` compiles the terminal emulator's stub instead of libghostty-vt, and so does not fetch ghostty.
    const with_terminal = b.option(bool, "terminal", "Build the terminal emulator (libghostty-vt); false compiles the stub") orelse true;
    const version = displayVersion(b, manifest.version);

    // What both editors import as `build_options`: the version they print (`--version`) and install in `VERSION`.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);

    const gris = b.dependency("gris", .{ .target = target, .optimize = optimize }).module("gris");
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize }).module("vaxis");

    // The editor core: no window, no terminal, no UI. A module of its own, so the compiler keeps the direction: the
    // interfaces import it, and nothing in it can reach into them.
    const syntax = createSyntax(b, target, optimize);
    // what a language server and a debug adapter share: the framing and the process on pipes
    const rpc = b.addModule("rpc", .{
        .root_source_file = b.path("src/rpc/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // the protocol a host speaks with a tool: typed messages, codecs, pictures, and the service loop on stdin/stdout (imports only std)
    const protocol = b.addModule("protocol", .{
        .root_source_file = b.path("src/protocol/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // version control (git): the line diff, where the repository is, the committed text of a file (no editor types)
    const vcs = b.addModule("vcs", .{
        .root_source_file = b.path("src/vcs/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // a debug-adapter client: the launch configuration and the protocol (no editor types)
    const dap = b.addModule("dap", .{
        .root_source_file = b.path("src/dap/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "rpc", .module = rpc }},
    });
    // a language-server client: the wire format and the protocol (no editor types)
    const lsp = b.addModule("lsp", .{
        .root_source_file = b.path("src/lsp/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "rpc", .module = rpc }},
    });
    // a language server for the tests: answers the handshake and publishes a diagnostic where the text says ERROR or WARN
    const fake_lsp = b.addExecutable(.{
        .name = "fake-lsp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fake_lsp.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "lsp", .module = lsp }},
        }),
    });
    // a debug adapter for the tests: runs a script of stops over the breakpoints it is given
    const fake_dap = b.addExecutable(.{
        .name = "fake-dap",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fake_dap.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "rpc", .module = rpc }},
        }),
    });
    // an Agent Client Protocol client: the protocol and a process on pipes (no editor types; names no agent)
    const acp = b.addModule("acp", .{
        .root_source_file = b.path("src/acp/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "rpc", .module = rpc }},
    });
    // an agent for the tests: speaks ACP on its standard input and output and does the scenario its first argument names
    const fake_acp = b.addExecutable(.{
        .name = "fake-acp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fake_acp.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const acp_test_options = b.addOptions();
    acp_test_options.addOptionPath("fake_acp", fake_acp.getEmittedBin());
    // the ACP client's tests also know where the fake agent is (the module is the same file, with one import more)
    const acp_tests = b.createModule(.{
        .root_source_file = b.path("src/acp/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "rpc", .module = rpc },
            .{ .name = "test_options", .module = acp_test_options.createModule() },
        },
    });
    const editor_test_options = b.addOptions();
    editor_test_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    editor_test_options.addOptionPath("fake_dap", fake_dap.getEmittedBin());
    editor_test_options.addOptionPath("fake_acp", fake_acp.getEmittedBin());

    const editor = b.createModule(.{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "syntax", .module = syntax },
            .{ .name = "lsp", .module = lsp },
            .{ .name = "dap", .module = dap },
            .{ .name = "vcs", .module = vcs },
            .{ .name = "acp", .module = acp },
        },
    });

    // The chords both hosts share: host code that depends on the core's catalog, never the other way round.
    const keymap = b.createModule(.{
        .root_source_file = b.path("src/keymap/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
        },
    });

    // The window editor's tiling model: where each pane is, the split tree, the docks and the drop rules. Pure (it imports `gris.Rect` only).
    const tiles = b.createModule(.{
        .root_source_file = b.path("src/tiles/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "gris", .module = gris },
        },
    });

    // What a program that is not the user may ask of a running editor (read-only ops, sessions, the sequence of events): host code both interfaces share.
    // It reaches the editor only through `Runtime`, and the protocol only for its MessagePack reader and writer. The terminal editor imports it; the desktop editor does not yet.
    const listen = b.createModule(.{
        .root_source_file = b.path("src/listen/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
            .{ .name = "protocol", .module = protocol },
            .{ .name = "vcs", .module = vcs },
        },
    });

    // The listener as a host runs it: the transport started in place, its status for the bar, the leader's actions, the proposals' review. Both editors import it.
    const listening = b.createModule(.{
        .root_source_file = b.path("src/listening.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
            .{ .name = "keymap", .module = keymap },
            .{ .name = "listen", .module = listen },
        },
    });

    // `lcod-mcp`: an MCP server (standard input and output) that lets an agent read a running editor started with `--listen`. A client of the protocol and nothing else:
    // it imports no editor code. Installed by the default install, next to `lcod`, because the editor gives it to its agent (`LCOD_MCP` names another); `zig build mcp` builds just this.
    const mcp = b.addExecutable(.{
        .name = "lcod-mcp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mcp/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "protocol", .module = protocol },
                .{ .name = "build_options", .module = build_options.createModule() },
            },
        }),
    });
    b.step("mcp", "Build lcod-mcp, the MCP server for agents, into zig-out/bin").dependOn(&b.addInstallArtifact(mcp, .{}).step);

    // The desktop editor, on gris: `lcod-desktop`, and `zig build run-desktop`.
    const desktop = b.addExecutable(.{
        .name = "lcod-desktop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gris", .module = gris },
                .{ .name = "editor", .module = editor },
                .{ .name = "keymap", .module = keymap },
                .{ .name = "tiles", .module = tiles },
                .{ .name = "listening", .module = listening },
                .{ .name = "dap", .module = dap },
                .{ .name = "build_options", .module = build_options.createModule() },
            },
        }),
    });
    b.installArtifact(mcp);
    if (with_desktop) b.installArtifact(desktop);
    const run_desktop = b.addRunArtifact(desktop);
    run_desktop.addPassthruArgs();
    b.step("run-desktop", "Run the desktop editor").dependOn(&run_desktop.step);

    // The terminal editor, on libvaxis: `lcod`, and `zig build run`.
    const tui = b.addExecutable(.{
        .name = "lcod",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis },
                .{ .name = "editor", .module = editor },
                .{ .name = "keymap", .module = keymap },
                .{ .name = "listen", .module = listen },
                .{ .name = "listening", .module = listening },
                .{ .name = "protocol", .module = protocol },
                .{ .name = "build_options", .module = build_options.createModule() },
            },
        }),
    });
    b.installArtifact(tui);
    const run_tui = b.addRunArtifact(tui);
    run_tui.addPassthruArgs();
    b.step("run", "Run the terminal editor").dependOn(&run_tui.step);

    // `zig build install` (or just `zig build`): the programs, a desktop entry, the documents and the version.
    if (with_desktop and target.result.os.tag != .windows) b.installFile("packaging/linux/lcod-desktop.desktop", "share/applications/lcod-desktop.desktop");
    // The icon: the freedesktop theme sizes beside the desktop entry (`Icon=lcod`), and the Windows icon where the installer's shortcut finds it.
    if (with_desktop and target.result.os.tag != .windows) b.installDirectory(.{ .source_dir = b.path("packaging/icons/hicolor"), .install_dir = .prefix, .install_subdir = "share/icons/hicolor" });
    if (with_desktop and target.result.os.tag == .windows) b.installFile("packaging/icons/lcod.ico", "share/lcod/lcod.ico");
    installDoc(b, "README.md");
    installDoc(b, "LICENSE");
    installDoc(b, "THIRD_PARTY_NOTICES.md");
    installDoc(b, "docs/ROADMAP.md");
    installDoc(b, "docs/ARCHITECTURE.md");
    installDoc(b, "docs/STATUS.md");
    // written by the user-guide task; it may not be here yet, and a missing document must not fail the install. Watching
    // the directory (which exists) makes a guide that appears later re-run the configure phase, so it is installed then.
    b.dependOnDirectoryMetadata(b.path("docs"));
    if (fileExists(b, "docs/USER_GUIDE.md")) installDoc(b, "docs/USER_GUIDE.md");
    const version_file = b.addWriteFiles().add("VERSION", b.fmt("{s}\n", .{version}));
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(version_file, .prefix, "share/lcod/VERSION").step);

    // compile both programs without running either (the run steps open windows and terminals)
    const check_step = b.step("check", "Compile the desktop and terminal editors without running them");
    check_step.dependOn(&desktop.step);
    check_step.dependOn(&tui.step);
    // the adapter for agents has no Windows build yet (it looks for editors by a pid and a unix socket)
    if (target.result.os.tag != .windows) check_step.dependOn(&mcp.step);

    const test_step = b.step("test", "Run tests");
    // the editor's own tests also know where the fake language server is (the module is the same file, with one import more)
    const editor_tests = b.createModule(.{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "syntax", .module = syntax },
            .{ .name = "lsp", .module = lsp },
            .{ .name = "dap", .module = dap },
            .{ .name = "vcs", .module = vcs },
            .{ .name = "acp", .module = acp },
            .{ .name = "test_options", .module = editor_test_options.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = editor_tests })).step);
    // the listener's tests run against a real runtime and the fake language server
    const listen_tests = b.createModule(.{
        .root_source_file = b.path("src/listen/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
            .{ .name = "protocol", .module = protocol },
            .{ .name = "vcs", .module = vcs },
            .{ .name = "test_options", .module = editor_test_options.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = listen_tests })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = listening })).step);
    // the adapter's tests: its own, and an end-to-end one against a real runtime and transport (so this root imports the editor and the listener)
    const mcp_tests = b.createModule(.{
        .root_source_file = b.path("src/mcp/test_root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
            .{ .name = "listen", .module = listen },
            .{ .name = "protocol", .module = protocol },
            .{ .name = "build_options", .module = build_options.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mcp_tests })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = syntax })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rpc })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = vcs })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = protocol })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lsp })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dap })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = acp_tests })).step);
    // the same, alone and quick (the ACP client while it is being written)
    b.step("test-acp", "Run the ACP client's tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = acp_tests })).step);
    // the keymap's tests also drive the fake debug adapter (the debug pane in the dock)
    const keymap_tests = b.createModule(.{
        .root_source_file = b.path("src/keymap/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "editor", .module = editor },
            .{ .name = "test_options", .module = editor_test_options.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = keymap_tests })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tiles })).step);
    // The terminal's lower layer (pty and emulator). `-Dterminal=false` compiles the stub, and ghostty is never fetched;
    // with it on, the emulator is libghostty-vt's Zig module (a source dependency: no archive and no headers of ours).
    const term_options = b.addOptions();
    term_options.addOption(bool, "terminal", with_terminal);
    const term_module = b.createModule(.{ .root_source_file = b.path("src/term/root.zig"), .target = target, .optimize = optimize, .link_libc = true });
    term_module.addImport("build_options", term_options.createModule());
    if (with_terminal) {
        if (b.lazyDependency("ghostty", .{ .target = target, .optimize = optimize, .@"emit-lib-vt" = true, .simd = false })) |d|
            term_module.addImport("ghostty-vt", d.module("ghostty-vt"));
    }
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = term_module })).step);
    desktop.root_module.addImport("term", term_module);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = desktop.root_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tui.root_module })).step);

    // the editor against the real zls (opt-in: it needs zls installed and takes seconds)
    const run_zls = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/zls_real.zig"),
            .target = target,
            .imports = &.{.{ .name = "editor", .module = editor }},
        }),
    }));
    b.step("test-zls", "Run the editor against the real zls (skipped when it is not installed)").dependOn(&run_zls.step);

    // the same against the real clangd (opt-in, skipped when it is not installed)
    const run_clangd = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/clangd_real.zig"),
            .target = target,
            .imports = &.{.{ .name = "editor", .module = editor }},
        }),
    }));
    b.step("test-clangd", "Run the editor against the real clangd (skipped when it is not installed)").dependOn(&run_clangd.step);

    // the editor's debugging against the real lldb-dap (opt-in, like test-zls), on a program built with debug info
    const debuggee = b.addExecutable(.{
        .name = "debuggee",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/debuggee.zig"),
            .target = target,
            .optimize = .Debug,
        }),
    });
    const dap_options = b.addOptions();
    dap_options.addOptionPath("debuggee", debuggee.getEmittedBin());
    dap_options.addOptionPath("debuggee_source", b.path("tests/debuggee.zig"));
    const run_dap = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/dap_real.zig"),
            .target = target,
            .imports = &.{
                .{ .name = "editor", .module = editor },
                .{ .name = "options", .module = dap_options.createModule() },
            },
        }),
    }));
    b.step("test-dap", "Run the editor's debugging against the real lldb-dap and debugpy (each skipped when not installed)").dependOn(&run_dap.step);

    // the seam: hosts reach the editor only through its runtime (reads the sources, so it runs from the repository root)
    const run_seam = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/seam_check.zig"),
            .target = target,
        }),
    }));
    run_seam.setCwd(b.path("."));
    run_seam.has_side_effects = true; // it reads the sources at run time, which the cache cannot see: always run it
    test_step.dependOn(&run_seam.step);

    // `zig build screen -- [files] -- step...`: drives `lcod --embed` over pipes and prints the screen (tests/screen.zig)
    const screen_mod = b.createModule(.{
        .root_source_file = b.path("tests/screen.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "protocol", .module = protocol }},
    });
    const screen = b.addExecutable(.{ .name = "lcod-screen", .root_module = screen_mod });
    const run_screen = b.addRunArtifact(screen);
    run_screen.addArg("--lcod");
    run_screen.addArtifactArg(tui);
    run_screen.addPassthruArgs();
    b.step("screen", "Drive the terminal editor with no terminal and print its screen: -- [files] -- step...").dependOn(&run_screen.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = screen_mod })).step);

    // the command line of both programs, run for real and without a pty: version, help and an unknown option
    const cli_options = b.addOptions();
    cli_options.addOptionPath("tui_bin", tui.getEmittedBin());
    cli_options.addOptionPath("desktop_bin", desktop.getEmittedBin());
    cli_options.addOption([]const u8, "version", version);
    const run_cli_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/cli.zig"),
            .target = target,
            .imports = &.{.{ .name = "options", .module = cli_options.createModule() }},
        }),
    }));
    test_step.dependOn(&run_cli_tests.step);

    // the terminal editor driven through a pseudo-terminal (POSIX only: no pty on Windows)
    const tui_options = b.addOptions();
    tui_options.addOptionPath("tui_bin", tui.getEmittedBin());
    tui_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    tui_options.addOptionPath("fake_dap", fake_dap.getEmittedBin());
    tui_options.addOptionPath("fake_acp", fake_acp.getEmittedBin());
    const run_tui_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tui_pty.zig"),
            .target = target,
            .link_libc = true,
            .imports = &.{
                .{ .name = "options", .module = tui_options.createModule() },
                .{ .name = "protocol", .module = protocol },
            },
        }),
    }));
    b.step("test-tui", "Run the terminal editor's tests (it runs in a pseudo-terminal)").dependOn(&run_tui_tests.step);
    if (target.result.os.tag != .windows) test_step.dependOn(&run_tui_tests.step);
}
