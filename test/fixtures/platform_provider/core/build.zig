const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("labelle-core", .{ .root_source_file = b.path("core.zig") });
}
