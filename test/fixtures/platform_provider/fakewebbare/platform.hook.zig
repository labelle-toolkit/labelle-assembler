//! Platform hook fixture (labelle-assembler#996, contract v1). std only.
//! Shaped like labelle-web: `configure` returns no `dep_options` fields, so
//! none of the backend's `.platform_options` comes from this provider.
const std = @import("std");

var wire_calls: u32 = 0;

pub fn configure(b: *std.Build, ctx: anytype) struct { dep_options: struct {} = .{} } {
    _ = b;
    std.debug.print("pp-event: provider-configure platform={s} target={s}\n", .{ @tagName(ctx.platform), @tagName(ctx.target.result.cpu.arch) });
    return .{};
}

pub fn wire(b: *std.Build, ctx: anytype) void {
    wire_calls += 1;
    if (wire_calls != 1) @panic("pp: wire called more than once");
    const root = ctx.root_module;
    const provider = ctx.provider_dep.module("fake_storage");
    // One runtime instance: the game root, every backend module and the
    // provider all agree.
    if (root.import_table.get("platform_provider") != provider) @panic("pp: game root lacks the provider module");
    for ([_][]const u8{ "backend_gfx", "backend_input", "backend_audio", "backend_window" }) |name| {
        const m = root.import_table.get(name) orelse @panic("pp: backend module missing");
        if (m.import_table.get("platform_provider") != provider) @panic("pp: backend module still imports its pinned provider");
    }
    // One core: the provider's own core dep was unified with the game's.
    if (provider.import_table.get("labelle-core") != root.import_table.get("labelle-core")) @panic("pp: provider core differs from the game core");
    // Contribute a target-specific C source once, wasm only.
    if (ctx.target.result.cpu.arch.isWasm()) {
        ctx.root_module.addCSourceFile(.{ .file = ctx.provider_dep.path("src/bridge.c"), .flags = &.{} });
        std.debug.print("pp-event: provider-wire c-source=bridge.c\n", .{});
    }
    _ = b;
    std.debug.print("pp-event: provider-wire injection=ok configured=none\n", .{});
}
