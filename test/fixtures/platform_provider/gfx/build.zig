const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("labelle-gfx", .{ .root_source_file = b.path("gfx.zig") });
}
