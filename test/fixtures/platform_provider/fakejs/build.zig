const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("labelle_fakejs", .{ .root_source_file = b.path("src/plugin.zig") });
}
