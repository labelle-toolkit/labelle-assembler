//! Platform provider composition e2e (labelle-assembler#996).
//!
//! A fake backend (`backends/pp_v2`) and two interchangeable fake providers
//! (`test/fixtures/platform_provider/{fakeandroid,fakeweb}`) are REAL tiny
//! packages. For each target this test generates the game build.zig, stages
//! the hooks next to it, writes a build.zig.zon with path dependencies, and
//! runs `zig build -l` (the configure phase: every `build()` runs, nothing is
//! compiled). The fixtures print `pp-event:` lines and panic on a broken
//! contract, so the run proves:
//!   - `configure` runs before the backend's build script, whose option
//!     `fake_sysroot` can only come from the configure result;
//!   - `wire` runs exactly once, before the backend's `post_wire`;
//!   - the provider module replaces the backend's pinned `platform_provider`
//!     in every backend module and in the game root, and shares the game core;
//!   - the web provider contributes its C source once, on wasm only;
//!   - a target with no provider (desktop) gets none of it;
//!   - a plugin's `.web_js` reaches the provider's `link` stage after
//!     `post_wire` (labelle-assembler#1024), and a provider without `link`
//!     stops the build.
//! The selection errors (two providers, unsupported contract, missing hook)
//! are unit-tested in src/platform_provider.zig.

const std = @import("std");
const generate = @import("generator");
const test_options = @import("test_options");
const pp = generate.platform_provider;

const io = std.testing.io;
const fixture = "test/fixtures/platform_provider";
const backend_pkg = generate.PluginDep{ .name = "pp_v2", .repo = "local:backends/pp_v2" };
const both_providers = [_]generate.PluginDep{
    .{ .name = "fakeandroid", .repo = "local:" ++ fixture ++ "/fakeandroid" },
    .{ .name = "fakeweb", .repo = "local:" ++ fixture ++ "/fakeweb" },
};

const Generated = struct {
    build_zig: []const u8,
    selected: ?pp.Selected,

    fn deinit(self: Generated, a: std.mem.Allocator) void {
        a.free(self.build_zig);
        if (self.selected) |s| s.deinit(a);
    }
};

fn gen(a: std.mem.Allocator, platform: generate.Platform, plugins: []const generate.PluginDep) !Generated {
    const cfg = generate.ProjectConfig{ .name = "pp", .ecs = .mock, .platform = platform, .backend_package = backend_pkg, .plugins = plugins };
    const selected = try pp.select(a, cfg, ".");
    errdefer if (selected) |s| s.deinit(a);
    const web_js = try generate.plugin_web_js.collect(a, cfg, ".");
    defer generate.plugin_web_js.freeEntries(a, web_js);
    const build_zig = try generate.generateBuildZig(a, cfg, .{
        .project_dir = ".",
        .backend_manifest_name = "backend.manifest.v2.zon",
        .platform_provider = if (selected) |s| .{ .plugin_name = s.plugin_name, .module = s.module } else null,
        .plugin_web_js = web_js,
    });
    return .{ .build_zig = build_zig, .selected = selected };
}

fn absFixture(a: std.mem.Allocator, rel: []const u8) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, rel, a);
}

/// Write the generated project and run `zig build -l` on it. Returns stderr.
fn runConfigure(a: std.mem.Allocator, g: Generated) ![]const u8 {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = g.build_zig });
    const hook = try std.Io.Dir.cwd().readFileAlloc(io, "backends/pp_v2/backend.hook.zig", a, .limited(64 * 1024));
    defer a.free(hook);
    try tmp.dir.writeFile(io, .{ .sub_path = "backend_build_hook.zig", .data = hook });

    var zon: std.Io.Writer.Allocating = .init(a);
    defer zon.deinit();
    try zon.writer.writeAll(".{\n    .name = .pp_game,\n    .version = \"0.0.0\",\n    .fingerprint = 0xc20ab41e1234abcd,\n    .minimum_zig_version = \"0.17.1\",\n    .dependencies = .{\n");
    const deps = [_][2][]const u8{
        .{ "labelle_core", fixture ++ "/core" },
        .{ "labelle_gfx", fixture ++ "/gfx" },
        .{ "engine", fixture ++ "/engine" },
        .{ "labelle_pp", "backends/pp_v2" },
        .{ "labelle_fakeandroid", fixture ++ "/fakeandroid" },
        .{ "labelle_fakeweb", fixture ++ "/fakeweb" },
        .{ "labelle_fakewebbare", fixture ++ "/fakewebbare" },
        .{ "labelle_fakejs", fixture ++ "/fakejs" },
    };
    const out_abs = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(out_abs);
    for (deps) |d| {
        // Zig takes path dependencies relative to the build root only.
        const abs = try absFixture(a, d[1]);
        defer a.free(abs);
        const rel = try std.fs.path.relativeAlloc(a, out_abs, null, out_abs, abs);
        defer a.free(rel);
        // Forward slashes on every host (a Windows relative path uses backslashes).
        std.mem.replaceScalar(u8, rel, '\\', '/');
        try zon.writer.print("        .{s} = .{{ .path = \"{f}\" }},\n", .{ d[0], std.zig.fmtString(rel) });
    }
    try zon.writer.writeAll("    },\n    .paths = .{\"\"},\n}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = zon.written() });

    if (g.selected) |s| try pp.stage(a, s, out_abs);

    // The wasm preflight accepts an activated EMSDK; a fake one keeps the run
    // offline (the fixture backend never calls emcc).
    try tmp.dir.createDirPath(io, "emsdk/upstream/emscripten");
    try tmp.dir.writeFile(io, .{ .sub_path = "emsdk/upstream/emscripten/emcc", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "emsdk/upstream/emscripten/emcc.bat", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "emsdk/.emscripten", .data = "" });
    const emsdk = try std.fs.path.join(a, &.{ out_abs, "emsdk" });
    defer a.free(emsdk);
    var env = try std.testing.environ.createMap(a);
    defer env.deinit();
    try env.put("EMSDK", emsdk);

    const cache = try std.fs.path.join(a, &.{ out_abs, ".zig-cache" });
    defer a.free(cache);
    const result = try std.process.run(a, io, .{
        .argv = &.{ test_options.zig_exe, "build", "-l", "--cache-dir", cache },
        .cwd = .{ .path = out_abs },
        .environ_map = &env,
    });
    defer a.free(result.stdout);
    if (!(result.term == .exited and result.term.exited == 0)) {
        std.debug.print("generated build failed to configure:\n{s}\n--- build.zig ---\n{s}\n", .{ result.stderr, g.build_zig });
        a.free(result.stderr);
        return error.GeneratedBuildFailed;
    }
    return result.stderr;
}

fn indexOf(hay: []const u8, needle: []const u8) !usize {
    return std.mem.indexOf(u8, hay, needle) orelse {
        std.debug.print("missing `{s}` in:\n{s}\n", .{ needle, hay });
        return error.EventMissing;
    };
}

fn expectOrdered(events: []const u8, steps: []const []const u8) !void {
    var last: usize = 0;
    for (steps, 0..) |s, i| {
        const at = try indexOf(events, s);
        if (i > 0 and at <= last) {
            std.debug.print("`{s}` came before `{s}`:\n{s}\n", .{ s, steps[i - 1], events });
            return error.EventsOutOfOrder;
        }
        last = at;
    }
}

test "android: configure before the backend, one injected runtime, wire once before post_wire" {
    const a = std.testing.allocator;
    const g = try gen(a, .android, &both_providers);
    defer g.deinit(a);
    try std.testing.expectEqualStrings("fakeandroid", g.selected.?.plugin_name);
    const events = try runConfigure(a, g);
    defer a.free(events);
    try expectOrdered(events, &.{
        "pp-event: provider-configure platform=android target=aarch64",
        "pp-event: backend-build fake_sysroot=configured-by-android",
        "pp-event: provider-wire injection=ok configured=configured-by-android",
        "pp-event: backend-post_wire platform=android",
    });
    try std.testing.expect(std.mem.indexOf(u8, events, "c-source=bridge.c") == null);
}

test "wasm: the other provider, same mechanism, its C source added once" {
    const a = std.testing.allocator;
    const g = try gen(a, .wasm, &both_providers);
    defer g.deinit(a);
    try std.testing.expectEqualStrings("fakeweb", g.selected.?.plugin_name);
    const events = try runConfigure(a, g);
    defer a.free(events);
    try expectOrdered(events, &.{
        "pp-event: provider-configure platform=wasm target=wasm32",
        "pp-event: backend-build fake_sysroot=configured-by-web",
        "pp-event: provider-wire c-source=bridge.c",
        "pp-event: provider-wire injection=ok configured=configured-by-web",
        "pp-event: backend-post_wire platform=wasm",
    });
    const first = try indexOf(events, "c-source=bridge.c");
    try std.testing.expect(std.mem.indexOf(u8, events[first + 1 ..], "c-source=bridge.c") == null);
}

test "wasm: a provider that returns none of the backend's platform_options leaves them unset" {
    // labelle-web's shape: bgfx declares its Android NDK options, and the
    // wasm provider returns no `dep_options` fields. The build must configure,
    // and the backend must see the option as absent.
    const a = std.testing.allocator;
    const bare = [_]generate.PluginDep{.{ .name = "fakewebbare", .repo = "local:" ++ fixture ++ "/fakewebbare" }};
    const g = try gen(a, .wasm, &bare);
    defer g.deinit(a);
    try std.testing.expectEqualStrings("fakewebbare", g.selected.?.plugin_name);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, g.build_zig, "fn platformOption("));
    const events = try runConfigure(a, g);
    defer a.free(events);
    try expectOrdered(events, &.{
        "pp-event: provider-configure platform=wasm target=wasm32",
        "pp-event: backend-build fake_sysroot=(unset)",
        "pp-event: provider-wire injection=ok configured=none",
        "pp-event: backend-post_wire platform=wasm",
    });
}

test "desktop: no provider serves it, so nothing is configured, forwarded or injected" {
    const a = std.testing.allocator;
    const g = try gen(a, .desktop, &both_providers);
    defer g.deinit(a);
    try std.testing.expect(g.selected == null);
    try std.testing.expect(std.mem.indexOf(u8, g.build_zig, "platform_provider") == null);
    try std.testing.expect(std.mem.indexOf(u8, g.build_zig, "platform_configured") == null);
    const events = try runConfigure(a, g);
    defer a.free(events);
    _ = try indexOf(events, "pp-event: backend-build fake_sysroot=(unset)");
    try std.testing.expect(std.mem.indexOf(u8, events, "provider-") == null);
}

test "a project without the android provider has no reference to it on any target" {
    const a = std.testing.allocator;
    const web_only = [_]generate.PluginDep{both_providers[1]};
    for ([_]generate.Platform{ .desktop, .wasm }) |platform| {
        const g = try gen(a, platform, &web_only);
        defer g.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, g.build_zig, "fakeandroid") == null);
    }
    // Android with no android provider: no provider wiring at all.
    const g = try gen(a, .android, &web_only);
    defer g.deinit(a);
    try std.testing.expect(g.selected == null);
    try std.testing.expect(std.mem.indexOf(u8, g.build_zig, "platform_provider") == null);
}

test "the generated order: configure, backend dep, injection, wire, post_wire" {
    const a = std.testing.allocator;
    const g = try gen(a, .android, &both_providers);
    defer g.deinit(a);
    try expectOrdered(g.build_zig, &.{
        "const platform_configured = platform_provider_build_hook.configure(b, .{ .platform = .android,",
        "const backend_dep = b.dependency(\"labelle_pp\", .{ .target = android_target, .optimize = optimize, .fake_sysroot = platformOption(platform_configured.dep_options, \"fake_sysroot\") });",
        "const platform_provider_mod = plugin_fakeandroid_dep.module(\"fake_rt\");",
        "unifyCoreDiamond(b.allocator, platform_provider_mod, core_mod, gfx_mod, &core_diamond_visited);",
        "injectPlatformProvider(b.allocator, backend_window, platform_provider_mod, &platform_provider_visited);",
        "lib.root_module.addImport(\"platform_provider\", platform_provider_mod);",
        "platform_provider_build_hook.wire(b, .{ .platform = .android,",
        "backend_build_hook.post_wire(b, .{",
        "fn injectPlatformProvider(",
    });
}

const fakejs = generate.PluginDep{ .name = "fakejs", .repo = "local:" ++ fixture ++ "/fakejs" };

test "wasm: a plugin's .web_js reaches the provider's link stage after post_wire, in order" {
    const a = std.testing.allocator;
    const plugins = [_]generate.PluginDep{ both_providers[1], fakejs };
    const g = try gen(a, .wasm, &plugins);
    defer g.deinit(a);
    // Inside build(), after post_wire, before the helpers the footer appends.
    try expectOrdered(g.build_zig, &.{
        "backend_build_hook.post_wire(b, .{",
        "if (!@hasDecl(platform_provider_build_hook, \"link\"))",
        "plugin_fakejs_dep.path(\"web/fakejs.lib.js\")",
        "plugin_fakejs_dep.path(\"web/more.lib.js\")",
        "plugin_fakejs_dep.path(\"web/fakejs.pre.js\")",
        "fn unifyCoreDiamond(",
    });
    const events = try runConfigure(a, g);
    defer a.free(events);
    try expectOrdered(events, &.{
        "pp-event: backend-post_wire platform=wasm",
        "pp-event: provider-link library=fakejs.lib.js library=more.lib.js pre=fakejs.pre.js",
    });
}

test "desktop and android ignore .web_js; no .web_js emits no link call" {
    const a = std.testing.allocator;
    const with_js = [_]generate.PluginDep{ both_providers[0], both_providers[1], fakejs };
    for ([_]generate.Platform{ .desktop, .android }) |platform| {
        const g = try gen(a, platform, &with_js);
        defer g.deinit(a);
        try std.testing.expect(std.mem.indexOf(u8, g.build_zig, ".link(b,") == null);
    }
    const g = try gen(a, .wasm, &both_providers);
    defer g.deinit(a);
    try std.testing.expect(std.mem.indexOf(u8, g.build_zig, ".link(b,") == null);
}

test "wasm: a provider without a link stage stops the build when plugins declare .web_js" {
    const a = std.testing.allocator;
    const plugins = [_]generate.PluginDep{ .{ .name = "fakewebbare", .repo = "local:" ++ fixture ++ "/fakewebbare" }, fakejs };
    const g = try gen(a, .wasm, &plugins);
    defer g.deinit(a);
    try std.testing.expectError(error.GeneratedBuildFailed, runConfigure(a, g));
}
