const std = @import("std");
pub fn build(b: *std.Build) void {
    const core = b.dependency("labelle_core", .{}).module("labelle-core");
    _ = b.addModule("labelle_fakewebbare", .{ .root_source_file = b.path("src/plugin.zig") });
    // The runtime module: imports its OWN core instance, which the generated
    // build must unify with the game's.
    const rt = b.addModule("fake_storage", .{ .root_source_file = b.path("src/rt.zig") });
    rt.addImport("labelle-core", core);
}
