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

    const test_step = b.step("test", "Run the unit tests");
    test_step.dependOn(&run_proto_tests.step);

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
