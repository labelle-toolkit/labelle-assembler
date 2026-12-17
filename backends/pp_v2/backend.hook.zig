//! Platform-provider fixture backend hook (labelle-assembler#996).
const std = @import("std");

pub const Platform = enum { desktop, ios, android, wasm };

pub fn resolve_target(b: *std.Build, ctx: struct { platform: Platform }) struct { target: std.Build.ResolvedTarget } {
    std.debug.assert(ctx.platform == .android);
    return .{ .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android }) };
}

pub fn post_wire(b: *std.Build, ctx: anytype) void {
    _ = b;
    std.debug.print("pp-event: backend-post_wire platform={s}\n", .{@tagName(ctx.platform)});
}
