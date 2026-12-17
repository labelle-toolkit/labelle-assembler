const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("engine", .{ .root_source_file = b.path("engine.zig") });
}
