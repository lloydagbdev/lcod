const std = @import("std");
const system = @import("build/system.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const gris = b.createModule(.{
        .root_source_file = b.path("src/gris/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    system.configure(b, gris, target, optimize);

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

    const run_gris_tests = b.addRunArtifact(b.addTest(.{ .root_module = gris }));
    const run_exe_tests = b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module }));

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_gris_tests.step);
    test_step.dependOn(&run_exe_tests.step);
}
