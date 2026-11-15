const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gris = b.dependency("gris", .{ .target = target, .optimize = optimize }).module("gris");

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

    const run_core_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/core.zig"),
            .target = target,
        }),
    }));
    const run_viewport_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/viewport.zig"),
            .target = target,
        }),
    }));
    const run_exe_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_viewport_tests.step);
    if (target.result.os.tag != .windows) test_step.dependOn(&run_tui_tests.step);
}
