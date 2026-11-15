const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gris = b.dependency("gris", .{ .target = target, .optimize = optimize }).module("gris");

    // The editor core: no window, no terminal, no UI. A module of its own, so the compiler keeps the direction: the
    // interfaces import it, and nothing in it can reach into them.
    const editor = b.createModule(.{
        .root_source_file = b.path("src/editor/root.zig"),
        .target = target,
    });

    const exe = b.addExecutable(.{
        .name = "fugon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gris", .module = gris },
            },
        }),
    });
    b.installArtifact(exe);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const proposal = b.addExecutable(.{
        .name = "proposal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/proposal.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "gris", .module = gris },
                .{ .name = "editor", .module = editor },
            },
        }),
    });
    const run_proposal = b.addRunArtifact(proposal);
    run_proposal.addPassthruArgs();
    b.step("proposal", "Run the gris API proposal (a small editor)").dependOn(&run_proposal.step);

    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize }).module("vaxis");
    const tui_proposal = b.addExecutable(.{
        .name = "tui_proposal",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tui_proposal.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "vaxis", .module = vaxis },
                .{ .name = "editor", .module = editor },
            },
        }),
    });
    const run_tui_proposal = b.addRunArtifact(tui_proposal);
    run_tui_proposal.addPassthruArgs();
    b.step("tui_proposal", "Run the TUI editor skeleton (libvaxis)").dependOn(&run_tui_proposal.step);

    // the TUI driven through a pseudo-terminal (POSIX only: no pty on Windows)
    const tui_options = b.addOptions();
    tui_options.addOptionPath("tui_bin", tui_proposal.getEmittedBin());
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
    b.step("test-tui", "Run the TUI tests (the editor in a pseudo-terminal)").dependOn(&run_tui_tests.step);

    // compile every program without running any of them (the run steps open windows and terminals)
    const check_step = b.step("check", "Compile the app and both proposals without running them");
    check_step.dependOn(&exe.step);
    check_step.dependOn(&proposal.step);
    check_step.dependOn(&tui_proposal.step);

    const run_editor_tests = b.addRunArtifact(b.addTest(.{ .root_module = editor }));
    const run_viewport_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewport.zig"),
            .target = target,
        }),
    }));
    const run_exe_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_editor_tests.step);
    test_step.dependOn(&run_viewport_tests.step);
    if (target.result.os.tag != .windows) test_step.dependOn(&run_tui_tests.step);
}
