//! Platform-provider fixture backend (labelle-assembler#996). Its build script
//! runs inside the game's `b.dependency`, so `fake_sysroot` can only have come
//! from the provider's `configure`, which must have run before.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const sysroot = b.option([]const u8, "fake_sysroot", "Supplied by the platform provider");
    std.debug.print("pp-event: backend-build fake_sysroot={s}\n", .{sysroot orelse "(unset)"});

    // The pinned provider copy every renderer module imports today; the
    // assembler must replace it with the project's provider.
    const pinned = b.createModule(.{ .root_source_file = b.path("src/pinned_provider.zig") });
    for ([_][]const u8{ "gfx", "input", "audio", "window" }) |name| {
        const m = b.addModule(name, .{ .root_source_file = b.path("src/mod.zig"), .target = target, .optimize = optimize });
        m.addImport("platform_provider", pinned);
    }
}
