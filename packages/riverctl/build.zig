const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const proto = b.addModule("rcp_proto", .{
        .root_source_file = b.path("src/proto.zig"),
        .target = target,
        .optimize = optimize,
    });

    const proto_tests = b.addTest(.{ .root_module = proto });
    const run_proto_tests = b.addRunArtifact(proto_tests);

    // The JTAG link uses Linux usbdevfs, so it builds for the host only.
    const link = b.addModule("rcp_link", .{
        .root_source_file = b.path("src/link.zig"),
        .target = target,
        .optimize = optimize,
    });

    const link_tests = b.addTest(.{ .root_module = link });
    const run_link_tests = b.addRunArtifact(link_tests);

    const net = b.addModule("rcp_net", .{
        .root_source_file = b.path("src/net_link.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "rcp_proto", .module = proto }},
    });

    const net_tests = b.addTest(.{ .root_module = net });
    const run_net_tests = b.addRunArtifact(net_tests);

    const exe_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "rcp_proto", .module = proto },
            .{ .name = "rcp_link", .module = link },
            .{ .name = "rcp_net", .module = net },
        },
    });
    const exe = b.addExecutable(.{ .name = "riverctl", .root_module = exe_module });
    b.installArtifact(exe);

    const cli_tests = b.addTest(.{ .root_module = exe_module });
    const run_cli_tests = b.addRunArtifact(cli_tests);

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_cli_tests.step);
    test_step.dependOn(&run_proto_tests.step);
    test_step.dependOn(&run_link_tests.step);
    test_step.dependOn(&run_net_tests.step);

    const riscv_target = b.resolveTargetQuery(.{
        .cpu_arch = .riscv64,
        .os_tag = .freestanding,
        .abi = .none,
    });
    const check_obj = b.addObject(.{
        .name = "rcp_proto_riscv64",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/freestanding_check.zig"),
            .target = riscv_target,
            .optimize = .ReleaseSmall,
            .imports = &.{.{
                .name = "rcp_proto",
                .module = b.createModule(.{
                    .root_source_file = b.path("src/proto.zig"),
                    .target = riscv_target,
                    .optimize = .ReleaseSmall,
                }),
            }},
        }),
    });
    const check_step = b.step("check-freestanding", "Compile the codec for riscv64-freestanding");
    check_step.dependOn(&check_obj.step);
}
