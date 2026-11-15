const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gris = b.dependency("gris", .{ .target = target, .optimize = optimize }).module("gris");
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize }).module("vaxis");

    // The editor core: no window, no terminal, no UI. A module of its own, so the compiler keeps the direction: the
    // interfaces import it, and nothing in it can reach into them.
    const editor = b.createModule(.{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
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
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = editor })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = keymap })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = desktop.root_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tui.root_module })).step);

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
