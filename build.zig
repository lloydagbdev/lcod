const std = @import("std");

/// The C flags the tree-sitter runtime and the grammars are built with.
const c_flags: []const []const u8 = &.{ "-std=c11", "-D_DEFAULT_SOURCE", "-fno-sanitize=undefined" };

/// A pinned grammar dependency: its name in build.zig.zon, where its parser and optional scanner are, and where its highlight
/// query is. The query reaches `syntax.zig` as an embedded file under `query_name`.
const Grammar = struct {
    dep: []const u8,
    query_name: []const u8,
    src: []const u8 = "src",
    queries: []const u8 = "queries/highlights.scm",
    scanner: bool = false,
};

/// The languages this build highlights. Each needs an entry in `syntax/highlight.zig` and `syntax/syntax.zig` too (zcod, which
/// this was ported from, carries eighteen: adding one is a dependency here and a line in each of those).
const grammars = [_]Grammar{
    .{ .dep = "ts_zig", .query_name = "q_zig" },
    .{ .dep = "ts_c", .query_name = "q_c" },
    .{ .dep = "ts_json", .query_name = "q_json" },
};

/// The tree-sitter runtime (vendored: its own build.zig does not build here) and the grammars, as a module that has the C in it.
/// Only the editor module imports it.
fn createSyntax(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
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
        m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "parser.c" })), .flags = c_flags });
        if (g.scanner) m.addCSourceFile(.{ .file = pkg.path(b.pathJoin(&.{ g.src, "scanner.c" })), .flags = c_flags });
        m.addAnonymousImport(g.query_name, .{ .root_source_file = pkg.path(g.queries) });
    }
    return m;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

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
    const editor_test_options = b.addOptions();
    editor_test_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    editor_test_options.addOptionPath("fake_dap", fake_dap.getEmittedBin());

    const editor = b.createModule(.{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
        .imports = &.{
            .{ .name = "syntax", .module = syntax },
            .{ .name = "lsp", .module = lsp },
            .{ .name = "dap", .module = dap },
            .{ .name = "vcs", .module = vcs },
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

    // The desktop editor, on gris.
    const desktop = b.addExecutable(.{
        .name = "fugon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gris", .module = gris },
                .{ .name = "editor", .module = editor },
                .{ .name = "keymap", .module = keymap },
            },
        }),
    });
    b.installArtifact(desktop);
    const run_desktop = b.addRunArtifact(desktop);
    run_desktop.addPassthruArgs();
    b.step("run", "Run the desktop editor").dependOn(&run_desktop.step);

    // The terminal editor, on libvaxis.
    const tui = b.addExecutable(.{
        .name = "fugon-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis },
                .{ .name = "editor", .module = editor },
                .{ .name = "keymap", .module = keymap },
            },
        }),
    });
    b.installArtifact(tui);
    const run_tui = b.addRunArtifact(tui);
    run_tui.addPassthruArgs();
    b.step("run-tui", "Run the terminal editor").dependOn(&run_tui.step);

    // compile both programs without running either (the run steps open windows and terminals)
    const check_step = b.step("check", "Compile the desktop and terminal editors without running them");
    check_step.dependOn(&desktop.step);
    check_step.dependOn(&tui.step);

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
            .{ .name = "test_options", .module = editor_test_options.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = editor_tests })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = syntax })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = rpc })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = vcs })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = lsp })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = dap })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = keymap })).step);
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
    b.step("test-dap", "Run the editor's debugging against the real lldb-dap (skipped when it is not installed)").dependOn(&run_dap.step);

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

    // the terminal editor driven through a pseudo-terminal (POSIX only: no pty on Windows)
    const tui_options = b.addOptions();
    tui_options.addOptionPath("tui_bin", tui.getEmittedBin());
    tui_options.addOptionPath("fake_lsp", fake_lsp.getEmittedBin());
    tui_options.addOptionPath("fake_dap", fake_dap.getEmittedBin());
    const run_tui_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/tui_pty.zig"),
            .target = target,
            .link_libc = true,
            .imports = &.{
                .{ .name = "options", .module = tui_options.createModule() },
            },
        }),
    }));
    b.step("test-tui", "Run the terminal editor's tests (it runs in a pseudo-terminal)").dependOn(&run_tui_tests.step);
    if (target.result.os.tag != .windows) test_step.dependOn(&run_tui_tests.step);
}
