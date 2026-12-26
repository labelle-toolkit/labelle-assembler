//! The event unions `main.zig` declares: `PluginEvents`, `GameEvents` and
//! `AllHookPayloads` (RFC-PLUGIN-EVENTS phase 1, labelle-assembler#174). The
//! assertions check the emitted Zig source.

const std = @import("std");
const zspec = @import("zspec");
const generator = @import("generator");

test {
    zspec.runAll(@This());
}

const tiny_template_with_events =
    \\const std = @import("std");
    \\const engine = @import("labelle-engine");
    \\{{game_events_block}}{{all_hook_payloads_block}}{{lifecycle}}
;

const tiny_lifecycle_events =
    \\pub fn main() !void {}
    \\
;

pub const PluginEvents = struct {
    test "no plugins, no game events: AllHookPayloads stays the original engine.HookPayload form" {
        const allocator = std.testing.allocator;

        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generator.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
            // No plugins, no events/ scan — the pre-RFC backward-compat
            // shape that every existing game keeps building on.
        };

        const main_zig = try generator.generateMainZigFromTemplate(
            allocator,
            tiny_template_with_events,
            cfg,
            tiny_lifecycle_events,
            &.{},
            &.{}, // prefab_names
            &.{}, // jsonc_scene_names
            &.{}, // scene_manifests
            &.{}, // component_names
            &.{}, // hook_names
            &.{}, // event_names
            &.{}, // enum_names
            &.{}, // view_names
            &.{}, // gizmo_names
            &.{}, // animation_names
            &.{}, // plugin_events
        );
        defer allocator.free(main_zig);

        // The legacy single-payload form — every shipped game has this
        // exact line today, and our RFC-PLUGIN-EVENTS phase 1 must not
        // touch it when neither game events nor plugins exist.
        try std.testing.expect(std.mem.indexOf(
            u8,
            main_zig,
            "const AllHookPayloads = engine.HookPayload(EcsBackend.Entity);",
        ) != null);
        // `PluginEvents` decl must NOT exist in the no-plugin case.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "PluginEvents") == null);
    }

    test "plugins present: emits a PluginEvents union(enum) literal and merges it into AllHookPayloads" {
        const allocator = std.testing.allocator;

        // Mirrors bouncing-ball's `.plugins = .{.{ .name = \"box2d\" }}`:
        // a single plugin with an identifier-safe name. The discovery
        // walk runs at assembler time (against `<plugin>/src/root.zig`),
        // but here we drive the codegen directly with a pre-built
        // `plugin_events` slice so the test doesn't depend on a real
        // checkout on disk.
        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generator.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
            .plugins = &.{
                .{ .name = "box2d", .repo = "local:../labelle-box2d" },
            },
        };

        const pe = [_]generator.main_zig.PluginEvent{
            .{ .plugin_import_name = "box2d", .plugin_sanitized = "box2d", .event_name = "collision_begin" },
        };

        const main_zig = try generator.generateMainZigFromTemplate(allocator, tiny_template_with_events, cfg, tiny_lifecycle_events, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &pe, // plugin_events
        );
        defer allocator.free(main_zig);

        // PluginEvents decl is emitted as a `pub const union(enum)`
        // literal — no `@Union` builtin (its zero-field result is
        // uninstantiable, see writePluginEventsBlock for context).
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const PluginEvents = union(enum) {") != null);
        // Plugin-qualified variant tag — `<plugin>__<event>` — uses `__`
        // as the separator because `.` is not a valid Zig identifier
        // character. The codegen writes the field out directly.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "box2d__collision_begin") != null);
        // The plugin module is imported by its project.labelle name —
        // the exact same `@import(\"box2d\")` form `SystemRegistry`
        // and `ComponentRegistryWithPlugins` already use.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "@import(\"box2d\")") != null);
        // Merged into the SAME AllHookPayloads — no parallel dispatcher.
        // RFC-PLUGIN-EVENTS phase 3: when plugins declare events,
        // `GameEvents` widens to fold in `PluginEvents` (via the
        // assembler-emitted `MergeHookPayloads(.{ GameEventsRaw,
        // PluginEvents })`), so `AllHookPayloads` only references the
        // widened `GameEvents`. Without any events/*.zig scan,
        // `GameEvents = PluginEvents` directly (skipping the merge).
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const GameEvents = PluginEvents;") != null);
        try std.testing.expect(std.mem.indexOf(
            u8,
            main_zig,
            "AllHookPayloads = engine.core.MergeHookPayloads(.{ engine.HookPayload(EcsBackend.Entity), GameEvents })",
        ) != null);

        // Validate the emitted Zig parses cleanly — a literal
        // `union(enum)` with the wrong field syntax would silently
        // round-trip past the indexOf checks above.
        const sentinel_src = try allocator.dupeSentinel(u8, main_zig, 0);
        defer allocator.free(sentinel_src);
        var ast = try std.zig.Ast.parse(allocator, sentinel_src, .{});
        defer ast.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
    }

    test "plugin name with dashes is sanitized to a Zig-identifier-safe prefix" {
        const allocator = std.testing.allocator;

        // A hyphenated name (`labelle-imgui`) is a plausible
        // project.labelle entry; the variant tag `<plugin>__<event>`
        // must collapse `-` to `_` so it parses as a Zig identifier.
        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generator.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
            .plugins = &.{
                .{ .name = "labelle-imgui", .repo = "" },
            },
        };

        const pe = [_]generator.main_zig.PluginEvent{
            .{ .plugin_import_name = "labelle-imgui", .plugin_sanitized = "labelle_imgui", .event_name = "frame_start" },
        };

        const main_zig = try generator.generateMainZigFromTemplate(allocator, tiny_template_with_events, cfg, tiny_lifecycle_events, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &pe, // plugin_events
        );
        defer allocator.free(main_zig);

        // The sanitized identifier is used as the variant tag prefix
        // (`<plugin_sanitized>__<event>`); the original name is what
        // `@import(...)` resolves against.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "labelle_imgui__frame_start") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "@import(\"labelle-imgui\")") != null);
    }

    test "GameEvents widens to fold PluginEvents into the same AllHookPayloads merge" {
        const allocator = std.testing.allocator;

        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generator.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
            .plugins = &.{
                .{ .name = "box2d", .repo = "" },
            },
        };

        const pe = [_]generator.main_zig.PluginEvent{
            .{ .plugin_import_name = "box2d", .plugin_sanitized = "box2d", .event_name = "collision_begin" },
        };

        const main_zig = try generator.generateMainZigFromTemplate(allocator, tiny_template_with_events, cfg, tiny_lifecycle_events, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{"player_attacked"}, // event_names — one game event
            &.{}, &.{}, &.{}, &.{}, &pe, // plugin_events
        );
        defer allocator.free(main_zig);

        // RFC-PLUGIN-EVENTS phase 3: when both game events AND plugins
        // are present, the assembler emits `GameEventsRaw` (the
        // events/*.zig scan) + `PluginEvents` (the plugin walk) and
        // **widens** `GameEvents` to fold both into a single merged
        // union via `MergeHookPayloads`. The engine main template's
        // `GameConfig(..., GameEvents)` slot lands on the merged type
        // unchanged (no template rename), so `game.emit(...)` accepts
        // both flavours.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const GameEventsRaw = union(enum)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const PluginEvents = union(enum)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const GameEvents = engine.core.MergeHookPayloads(.{ GameEventsRaw, PluginEvents })") != null);

        // `AllHookPayloads` only references the widened `GameEvents`
        // (not `PluginEvents` again) — referencing both would re-emit
        // every plugin variant twice and trip `MergeHookPayloads`'
        // duplicate-field check.
        const merge_str = "engine.core.MergeHookPayloads(.{ engine.HookPayload(EcsBackend.Entity), GameEvents })";
        try std.testing.expect(std.mem.indexOf(u8, main_zig, merge_str) != null);
    }

    test "every plugin event elided (#630): v1 shape kept, elision comments emitted, no PluginEvents decl" {
        const allocator = std.testing.allocator;

        const cfg: generator.ProjectConfig = .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generator.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
            .plugins = &.{
                .{ .name = "box2d", .repo = "" },
            },
        };

        // The consumption filter partitioned the whole discovery list
        // into `elided` — the codegen sees an EMPTY consumed list plus
        // the elided remainder through the scoped threadlocal (the same
        // wiring `root.zig` uses).
        const elided = [_]generator.main_zig.PluginEvent{
            .{ .plugin_import_name = "box2d", .plugin_sanitized = "box2d", .event_name = "collision_begin" },
        };
        defer generator.main_zig.main_template.plugin_events_elided = &.{};
        generator.main_zig.main_template.plugin_events_elided = &elided;

        const main_zig = try generator.generateMainZigFromTemplate(allocator, tiny_template_with_events, cfg, tiny_lifecycle_events, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, &.{}, // event_names — no game events either
            &.{}, &.{}, &.{}, &.{}, &.{}, // plugin_events — everything was filtered out
        );
        defer allocator.free(main_zig);

        // The v1 no-plugin-events shape: `GameEvents = void` (the
        // engine's `has_events` gate elides the event buffer), the
        // legacy single-payload `AllHookPayloads`, and NO `PluginEvents`
        // decl anywhere.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const GameEvents = void;") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "const AllHookPayloads = engine.HookPayload(EcsBackend.Entity);") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "pub const PluginEvents") == null);
        // …but the generated file still explains where the variant went.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "// elided (no consumer): box2d__collision_begin") != null);
    }
};
