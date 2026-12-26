//! The generated `game.zig` module: what hooks, scripts and tests reach as
//! `@import("game")`, and how `build.zig` wires it.

const std = @import("std");
const zspec = @import("zspec");
const generator = @import("generator");

test {
    zspec.runAll(@This());
}

pub const GameModuleBinding = struct {
    test "generateBuildZig declares a game_mod from a local game.zig and wires it into the exe imports" {
        const allocator = std.testing.allocator;

        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            // Post-#386 every built-in backend resolves to an EXTERNAL provider,
            // so repoint generation at the in-tree bgfx_v2 fixture
            // (`backends/bgfx_v2`, an offline v2 manifest) via an explicit
            // package + project_dir = "." (tests run with the repo root as cwd).
            .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
            .ecs = .mock,
        };

        const build_zig = try generator.generateBuildZig(allocator, cfg, .{ .project_dir = ".", .backend_manifest_name = "backend.manifest.v2.zon" });
        defer allocator.free(build_zig);

        // Module declaration: rooted at `game.zig`, with `labelle-engine`
        // in its import table so `@import("labelle-engine")` resolves
        // inside the shim.
        try std.testing.expect(std.mem.indexOf(u8, build_zig, "const game_mod = b.createModule(.{") != null);
        try std.testing.expect(std.mem.indexOf(u8, build_zig, ".root_source_file = b.path(\"game.zig\")") != null);

        // Imports on the exe root_module: `"game"` keyed at `game_mod`.
        // String-matching on the literal pair is the contract the
        // codegen relies on — `@import("game")` won't resolve without
        // this exact wiring.
        try std.testing.expect(std.mem.indexOf(u8, build_zig, ".{ .name = \"game\", .module = game_mod }") != null);

        // Test step must also import `"game"` so test files (and
        // flow-derived `.zig` files reached via the AllScripts wrapper)
        // see the same module.
        const test_step_idx = std.mem.indexOf(u8, build_zig, "addTest(").?;
        const game_in_tests = std.mem.indexOfPos(u8, build_zig, test_step_idx, ".{ .name = \"game\", .module = game_mod }");
        try std.testing.expect(game_in_tests != null);
    }

    test "game.zig shim re-exports Game and EntityId from labelle-engine" {
        const allocator = std.testing.allocator;
        // No plugins (or no plugin events) → empty list.
        const empty_pe: []const generator.main_zig.PluginEvent = &.{};
        const src = try generator.generateGameShim(allocator, empty_pe, .{});
        defer allocator.free(src);

        // `@import("game")` users expect both decls at the root.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const EntityId") != null);

        // The shim must source those decls from labelle-engine.
        try std.testing.expect(std.mem.indexOf(u8, src, "@import(\"labelle-engine\")") != null);

        // labelle-assembler#1025: `Game` is the project's AssembledGame
        // (exported by the generated main.zig, the compilation root), never
        // the default `engine.Game`. A hook casts its `game_ptr`,
        // which points at the AssembledGame, to `*Game` and reads fields.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game = if (@hasDecl(@import(\"root\"), \"Game\")) @import(\"root\").Game else engine.Game;") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game = engine.Game;") == null);
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const EntityId = Game.EntityType;") != null);

        // No plugin events → no `PluginEvents` block. The shim stays a tiny
        // re-export of `Game`/`EntityId`; only projects with events to
        // resolve (phase 3) get the union.
        try std.testing.expect(std.mem.indexOf(u8, src, "PluginEvents") == null);
    }

    test "game.zig shim re-exports PluginEvents when plugins are declared" {
        // A hook names its payload type as `@FieldType(game.PluginEvents,
        // "<tag>")`, so the `game.zig` shim must expose the union next
        // to `Game`/`EntityId`. The shim emission is now driven by the
        // pre-discovered event list — same shape `writePluginEventsBlock`
        // writes into `main.zig`.
        const allocator = std.testing.allocator;
        const pe = [_]generator.main_zig.PluginEvent{
            .{
                .plugin_import_name = "box2d",
                .plugin_sanitized = "box2d",
                .event_name = "collision_begin",
            },
        };
        const src = try generator.generateGameShim(allocator, &pe, .{});
        defer allocator.free(src);

        // The static prelude still re-exports the engine types verbatim.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const EntityId") != null);

        // The plugin-events block — shape-pinned by the same union the
        // assembler emits into `main.zig`. Hooks reflect on
        // this union, so the shim must spell `pub const PluginEvents` and import the plugin module by its declared
        // name.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const PluginEvents = union(enum) {") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "@import(\"box2d\")") != null);
        // Qualified-tag mapping is mechanical: `<plugin>.<event>` →
        // `<plugin>__<event>`. The shim builds the tag the same way
        // `main.zig` does, so the resolver consumes a single canonical
        // form.
        try std.testing.expect(std.mem.indexOf(u8, src, "box2d__collision_begin") != null);
    }

    test "tests-target shim instantiates Game over the real ecs backend (#275)" {
        // labelle-assembler#275: the `.labelle/tests/` shim must NOT
        // re-export `engine.Game` (mock backend). Instead it instantiates
        // `Game` over `@import("ecs_backend")` so a plugin's ECS iteration
        // (whose `QueryIterator.deinit` takes an allocator) compiles + runs
        // headless under `labelle test`.
        const allocator = std.testing.allocator;
        const empty_pe: []const generator.main_zig.PluginEvent = &.{};
        const src = try generator.generateGameShim(allocator, empty_pe, .{
            .is_tests_target = true,
            .ecs = .zig_ecs,
        });
        defer allocator.free(src);

        // Real ecs backend, not the mock re-export.
        try std.testing.expect(std.mem.indexOf(u8, src, "const EcsBackend = @import(\"ecs_backend\");") != null);
        // Not the default `pub const Game = engine.Game;` re-export
        // (note: `engine.GameConfig(` legitimately contains `engine.Game`).
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game = engine.Game;") == null);
        // Game is a GameConfig instantiation over EcsBackend + stub render.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game = engine.GameConfig(") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "engine.core.StubRender(EcsBackend.Entity)") != null);
        // labelle-assembler#1025: engine >= 7 `GameConfig` takes a
        // `VideoImpl` between audio and gui.
        try std.testing.expect(std.mem.indexOf(u8, src, "engine.StubAudio,\n    engine.StubVideo,\n    engine.StubGui,") != null);
        // EntityId still surfaced.
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const EntityId = Game.EntityType;") != null);
    }

    test "tests-target shim with mock ecs uses MockEcsBackend (#275)" {
        // A `.ecs = .mock` project has no `ecs_backend` module to import,
        // so the tests shim must declare `engine.MockEcsBackend(u32)`
        // directly — still a GameConfig instantiation (not the
        // `engine.Game` re-export), keeping the shape uniform.
        const allocator = std.testing.allocator;
        const empty_pe: []const generator.main_zig.PluginEvent = &.{};
        const src = try generator.generateGameShim(allocator, empty_pe, .{
            .is_tests_target = true,
            .ecs = .mock,
        });
        defer allocator.free(src);

        try std.testing.expect(std.mem.indexOf(u8, src, "const EcsBackend = engine.MockEcsBackend(u32);") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "@import(\"ecs_backend\")") == null);
        try std.testing.expect(std.mem.indexOf(u8, src, "pub const Game = engine.GameConfig(") != null);
    }

    test "tests-target build.zig wires ecs_backend into game_mod for non-mock ecs (#275)" {
        // The tests shim's `@import("ecs_backend")` only resolves if the
        // generated build.zig adds `ecs_backend` to `game_mod`'s import
        // table. The exe target must NOT carry this wiring (its shim
        // re-exports `engine.Game` and never imports ecs_backend).
        const allocator = std.testing.allocator;
        const cfg = generator.ProjectConfig{
            .name = "t",
            // Post-#386 every built-in resolves to an EXTERNAL provider, so
            // repoint at the in-tree bgfx_v2 fixture (`backends/bgfx_v2`)
            // via an explicit package + project_dir = "." (repo root = cwd).
            .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
            .ecs = .zig_ecs,
            .plugins = &.{.{ .name = "box2d", .repo = "local:x" }},
        };

        const tests_bz = try generator.generateBuildZig(allocator, cfg, .{ .is_tests_target = true, .project_dir = ".", .backend_manifest_name = "backend.manifest.v2.zon" });
        defer allocator.free(tests_bz);
        try std.testing.expect(std.mem.indexOf(u8, tests_bz, "overrideImport(game_mod, \"ecs_backend\", ecs_mod);") != null);

        const exe_bz = try generator.generateBuildZig(allocator, cfg, .{ .is_tests_target = false, .project_dir = ".", .backend_manifest_name = "backend.manifest.v2.zon" });
        defer allocator.free(exe_bz);
        try std.testing.expect(std.mem.indexOf(u8, exe_bz, "overrideImport(game_mod, \"ecs_backend\", ecs_mod);") == null);
    }
};
