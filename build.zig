const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // Default to ReleaseFast (.fast) instead of Zig's usual Debug
    // default: this binary is shipped to end users, so a plain
    // `zig build` should produce the optimized artifact. Measured
    // on the fixture, ReleaseSmall (.small) was ~25% slower for a
    // 3.3MB -> 2.0MB binary, so size comes from stripping (below),
    // not from a size-optimized codegen mode. Override explicitly
    // with -Doptimize=Debug (or .safe/.small) when needed.
    const optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size",
    ) orelse .fast;
    const yuku = b.dependency("yuku", .{ .target = target, .optimize = optimize });

    const exe = b.addExecutable(.{
        .name = "jundle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // Strip debug info/symbols in every non-Debug build.
            // This was most of the binary: 26MB -> 3.3MB, with no
            // runtime cost. Debug builds keep symbols for debugging.
            .strip = optimize != .debug,
            .imports = &.{.{ .name = "parser", .module = yuku.module("parser") }},
        }),
    });
    // Put each function/data item in its own section and let the
    // linker garbage-collect unreachable ones.
    exe.link_gc_sections = true;
    exe.link_function_sections = true;
    exe.link_data_sections = true;
    b.installArtifact(exe);
}
