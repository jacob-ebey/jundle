const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = .{ .explicit = &std.Target.wasm.cpu.mvp },
        .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
    });
    const optimize = b.standardOptimizeOption(.{});
    const yuku = b.dependency("yuku", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "jundle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "parser", .module = yuku.module("parser") }},
        }),
    });
    exe.entry = .disabled;
    exe.rdynamic = true;
    exe.stack_size = 4 * 1024 * 1024;
    b.installArtifact(exe);
}
