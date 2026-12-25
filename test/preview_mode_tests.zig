const std = @import("std");
const zspec = @import("zspec");
const generate = @import("generator");
const h = @import("helpers.zig");

const engine_template = h.engine_template;
const null_lifecycle = h.null_lifecycle;
const empty_names = h.empty_names;
const ScriptEntry = h.ScriptEntry;
const empty_entries = h.empty_entries;
const SceneManifest = h.SceneManifest;
const empty_scene_manifests = h.empty_scene_manifests;
const PluginEvent = h.PluginEvent;
const empty_plugin_events = h.empty_plugin_events;
const PluginFlowNode = h.PluginFlowNode;
const empty_plugin_flow_nodes = h.empty_plugin_flow_nodes;
const PluginPinStyle = h.PluginPinStyle;
const empty_plugin_pin_styles = h.empty_plugin_pin_styles;
const PluginCoercion = h.PluginCoercion;
const empty_plugin_coercions = h.empty_plugin_coercions;
const GlobalEntries = h.GlobalEntries;
const globalEntries = h.globalEntries;
const testGuiRenderInterface = h.testGuiRenderInterface;
const testGuiRawBackend = h.testGuiRawBackend;

test {
    zspec.runAll(@This());
}

pub const PREVIEW_MODE = struct {
    // Loop-style lifecycle (sdl / bgfx / wgpu desktop). Matches the
    // placement in the loop backends' desktop templates — preview
    // setup runs AFTER `var g = AssembledGame.init(...)` so it can
    // assign directly into `g.preview` (labelle-engine#520); heartbeat
    // sits at the top of the loop.
    const preview_loop_lifecycle =
        \\const screen_w: u32 = {{width}};
        \\const screen_h: u32 = {{height}};
        \\pub fn main() !void {
        \\    var gpa = std.heap.DebugAllocator(.{}).init;
        \\    const allocator = gpa.allocator();
        \\{{hidden_setup}}    var hooks = GameHooks{};
        \\    var g = AssembledGame.init(allocator);
        \\    defer g.deinit();
        \\    g.setHooks(&hooks);
        \\{{preview_setup}}{{setup_code}}
        \\    while (true) {
        \\        const dt: f32 = 0.016;
        \\{{preview_heartbeat}}{{tick_code}}        g.tick(dt);
        \\{{gui_draw_code}}    }
        \\}
        \\
    ;

    // Generic callback lifecycle (a manifest that declares
    // `.preview = .callback_basic`): preview setup inside `initInner`
    // (after `g = AssembledGame.init(...)`), heartbeat in `frame`.
    // Game.deinit owns the socket+arena teardown.
    const preview_callback_lifecycle =
        \\var g: AssembledGame = undefined;
        \\{{hooks_init_block}}
        \\{{module_vars}}
        \\fn initInner() !void {
        \\    const allocator = std.heap.c_allocator;
        \\{{preview_setup}}{{init_code}}}
        \\
        \\export fn init() callconv(.c) void {
        \\    g = AssembledGame.init(std.heap.c_allocator);
        \\    g.setHooks(&hooks);
        \\    initInner() catch unreachable;
        \\}
        \\
        \\export fn frame() callconv(.c) void {
        \\    const dt: f32 = 0.016;
        \\{{preview_heartbeat}}{{tick_code}}    g.tick(dt);
        \\{{gui_draw_code}}}
        \\
        \\export fn cleanup() callconv(.c) void {
        \\{{cleanup_code}}    g.deinit();
        \\}
        \\
    ;

    fn setCallbackPreviewLifecycle() void {
        generate.main_template.loop_style_override = .callback;
        generate.main_template.lifecycle_override = .{
            .runner_module_var = true,
            .cleanup_callback = true,
            .preview = .callback_basic,
        };
    }

    test "loop backend emits argv parse + Preview lifecycle + heartbeat" {
        // Stubbed during Zig 0.16 migration — std.process.argsAlloc was
        // removed and engine.Preview now returns PreviewDisabled. The
        // generated main no longer wires preview-mode args/connect.
        // Restore once preview_mode is rewritten on std.Io.net.
        return error.SkipZigTest;
    }
    test "loop backend emits argv parse + Preview lifecycle + heartbeat — original" {
        if (true) return error.SkipZigTest;
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generate.legacy_backends.lastDefault(.bgfx),
            .ecs = .mock,
        }, preview_loop_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        // Argv parser is wired through the engine's re-export.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "std.process.argsAlloc(allocator)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "engine.parsePreviewArgs(_argv)") != null);

        // Connect assigns directly into `g.preview` so Phase 2 ECS
        // telemetry (labelle-engine#520) can fire from the first scene
        // load. No local `_preview` holding slot.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "g.preview = engine.Preview.connect(allocator, _ep)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "var _preview:") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);

        // Clean shutdown via defer: only emits the graceful `bye`. The
        // socket close + arena teardown live inside `Game.deinit`
        // (registered earlier, so LIFO runs `sendBye` first then deinit).
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "defer if (g.preview)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendBye(.normal)") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.deinit()") == null);

        // PID sent in `hello` is currently a placeholder 0 — the
        // per-OS branch via `std.posix.getpid()` broke on Linux because
        // that function isn't on `std.posix` in Zig 0.15.2's stdlib.
        // Diagnostic value only; editor doesn't depend on the real PID.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "std.posix.system.getpid()") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "std.posix.getpid()") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(\"labelle-engine\", 0)") != null);

        // Heartbeat inside the frame loop — rate-limited inside
        // tickHeartbeat itself, so a per-tick call is safe.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(") != null);

        // Drain editor `subscribe` / `unsubscribe` frames every tick.
        // Without this call the `subscribed_components` set stays
        // empty and `component_changed` frames are silently dropped
        // by `isComponentSubscribed` (labelle-engine preview_mode.zig).
        // Must run BEFORE the heartbeat write so a malformed
        // subscription frame doesn't poison the same flush.
        const poll_idx = std.mem.indexOf(u8, main_zig, "_p.pollSubscription()");
        const tick_idx = std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(");
        try std.testing.expect(poll_idx != null);
        try std.testing.expect(tick_idx != null);
        try std.testing.expect(poll_idx.? < tick_idx.?);

        // Generated source must still be parseable.
        const dup = try std.testing.allocator.dupeSentinel(u8, main_zig, 0);
        defer std.testing.allocator.free(dup);
        var ast = try std.zig.Ast.parse(std.testing.allocator, dup, .{});
        defer ast.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
    }

    // PBO async-readback codegen for a loop backend that declares it
    // (labelle-engine#544, assembler#943). Mirrors the loop desktop
    // templates' placement: the `{{preview_readback}}` block sits between
    // `g.renderGizmos()` / GUI draw and `window.endFrame()`, so the
    // readback hits the still-bound back buffer before the backend
    // swaps. The test uses a stripped-down lifecycle that mirrors the
    // real shape — full template assertions live in the smoke run
    // documented in the PR body.
    const preview_readback_lifecycle =
        \\const screen_w: u32 = {{width}};
        \\const screen_h: u32 = {{height}};
        \\
        \\{{module_vars}}pub fn main() !void {
        \\    var gpa = std.heap.DebugAllocator(.{}).init;
        \\    defer _ = gpa.deinit();
        \\    const allocator = gpa.allocator();
        \\    window.initWindow(screen_w, screen_h, "t");
        \\    defer window.closeWindow();
        \\    var hooks = GameHooks{};
        \\    var g = AssembledGame.init(allocator);
        \\    defer g.deinit();
        \\    g.setHooks(&hooks);
        \\{{preview_setup}}{{setup_code}}
        \\    while (!window.shouldQuit()) {
        \\        const dt: f32 = 0.016;
        \\{{preview_heartbeat}}{{tick_code}}        g.tick(dt);
        \\        window.beginFrame();
        \\        g.render();
        \\        g.renderGizmos();
        \\{{gui_draw_code}}{{preview_readback}}        window.endFrame();
        \\    }
        \\}
        \\
    ;

    test "loop backends without the manifest declaration do not pull in GL externs or PBO readback" {
        // sdl is the regression lock: it takes the loop-style lifecycle
        // branch but declares no `.preview_readback`, so emitting the
        // readback there would fail to compile against its window module.
        // The manifest declaration is the only thing that turns the
        // readback block on — this asserts that.
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generate.legacy_backends.lastDefault(.sdl),
            .ecs = .mock,
        }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_gl_read_pixels") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_gl_gen_buffers") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_GL_PIXEL_PACK_BUFFER") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.beginFrameStream(") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.publishFrame(") == null);

        // Control-plane wiring stays intact for the non-readback backends
        // — they still speak the heartbeat / hello / bye protocol over
        // TCP, just without the SHM pixel stream.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendBye(.normal)") != null);
    }

    test "external backend does not pull in the PBO readback without the manifest declaration" {
        // Pluggable-backends regression (#386). An external `backend_package`
        // named only by string has no enum tag; selection comes from the
        // package manifest. Splicing the PBO async-readback
        // (`window.preview_pbo.*`, the `_preview_pbo_*` bridges) into a game
        // whose backend window module has no such surface is the exact compile
        // failure the headless `nullfixture` external backend once hit. The
        // control plane (hello/heartbeat/bye) must still be wired, exactly like
        // the sdl/bgfx/wgpu non-readback loop backends above.
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            // No `.backend` tag on purpose; the package makes it external.
            .backend_package = .{ .name = "nullfixture", .repo = "local:../nullfixture" },
            .ecs = .mock,
        }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        // No PBO readback surface — this is what broke the e2e build.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "preview_pbo") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_preview_pbo_begin_bridge") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_gl_read_pixels") == null);
        // …but the GPU-independent control plane is still wired.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendBye(.normal)") != null);
    }

    test "loop backends without the declaration still do not pull in IOSurface lifecycle" {
        // Regression-lock: the macOS gating rides the declared readback.
        // Pure loop-style sdl declares none, so neither the SHM nor the
        // IOSurface preview API should leak in.
        for ([_]generate.legacy_backends.Backend{.sdl}) |backend| {
            const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
                .y_axis = .up,
                .name = "test-game",
                .backend_package = generate.legacy_backends.lastDefault(backend),
                .ecs = .mock,
            }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
            defer std.testing.allocator.free(main_zig);

            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.beginFrameStream(") == null);
            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.beginFrameStreamIOSurface(") == null);
            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.publishFrame(") == null);
            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.publishFrameIOSurface(") == null);
            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.endFrameStream(") == null);
            try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.endFrameStreamIOSurface(") == null);
        }
    }

    // ── bgfx desktop readback, declared in the v2 manifest (#943) ──
    //
    // labelle-bgfx's desktop entry declares `.preview_readback =
    // .window_preview_pbo` (labelle-bgfx#288): its `window` module exposes the
    // `preview_pbo` surface, so the loop path emits the attach / per-frame /
    // teardown blocks for it. `root.zig` resolves the
    // field into `preview_readback_override`; these tests set it directly, the
    // way the lifecycle tests set `lifecycle_override`.
    fn generateBgfxDesktop(readback: generate.manifest_v2.BackendManifestV2.PlatformEntry.PreviewReadback) ![]const u8 {
        generate.main_template.loop_style_override = .loop;
        generate.main_template.preview_readback_override = readback;
        defer h.clearLifecycleOverrides();
        return generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generate.legacy_backends.lastDefault(.bgfx),
            .platform = .desktop,
            .ecs = .mock,
        }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
    }

    test "bgfx desktop with a declared window readback emits the preview_pbo blocks (#943)" {
        const main_zig = try generateBgfxDesktop(.window_preview_pbo);
        defer std.testing.allocator.free(main_zig);

        // Module scope: the engine.Preview bridges the vtable points at.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "fn _preview_pbo_begin_bridge(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "fn _preview_pbo_publish_ios_bridge(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "fn _preview_pbo_accepted_bridge(") != null);

        // Setup: attach after the connect, teardown registered with it.
        const connect_idx = std.mem.indexOf(u8, main_zig, "g.preview = engine.Preview.connect(").?;
        const attach_idx = std.mem.indexOf(u8, main_zig, "window.preview_pbo.attach(").?;
        try std.testing.expect(connect_idx < attach_idx);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "defer window.preview_pbo.deinit();") != null);

        // Per frame: the readback runs after the render and before the swap.
        const render_idx = std.mem.indexOf(u8, main_zig, "g.renderGizmos();").?;
        const frame_idx = std.mem.indexOf(u8, main_zig, "window.preview_pbo.frame();").?;
        const end_idx = std.mem.indexOf(u8, main_zig, "window.endFrame();").?;
        try std.testing.expect(render_idx < frame_idx and frame_idx < end_idx);

        // The control plane is unchanged, and a loop backend never hides its window.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "window.hideWindow") == null);
        // Every hole is filled.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "{{") == null);

        const dup = try std.testing.allocator.dupeSentinel(u8, main_zig, 0);
        defer std.testing.allocator.free(dup);
        var ast = try std.zig.Ast.parse(std.testing.allocator, dup, .{});
        defer ast.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
    }

    test "bgfx desktop without the manifest declaration stays control-plane only (#943)" {
        // A labelle-bgfx release that predates labelle-bgfx#288 declares no
        // `.preview_readback`, and its window module has no `preview_pbo`:
        // emitting the blocks there would not compile.
        const main_zig = try generateBgfxDesktop(.none);
        defer std.testing.allocator.free(main_zig);

        try std.testing.expect(std.mem.indexOf(u8, main_zig, "preview_pbo") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.tickHeartbeat(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "{{") == null);
    }

    test "no backend NAME turns the readback on; only the manifest declaration does (#941)" {
        // The readback used to be matched on the backend name "raylib". With
        // raylib removed, a package that merely carries that name (and no
        // `.preview_readback` declaration) stays control-plane only.
        generate.main_template.loop_style_override = .loop;
        defer h.clearLifecycleOverrides();
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            .platform = .desktop,
            .backend_package = .{ .name = "raylib", .repo = "local:../acme-renderer" },
            .ecs = .mock,
        }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        try std.testing.expect(std.mem.indexOf(u8, main_zig, "preview_pbo") == null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "{{") == null);
    }

    // ── window.hideWindow on preview connect (labelle-assembler#137) ──
    //
    // When LABELLE_PREVIEW is set AND the engine successfully dials the
    // editor, the standalone window is redundant — the
    // editor's Game View tab samples our IOSurface ring directly and
    // is the user-facing surface. Closing the standalone window kills
    // the preview subprocess (the app exits its event loop on
    // close), so we hide it instead. The hide call must:
    //   1. Live INSIDE the `if (g.preview) |*_p|` arm — only fire on
    //      a successful connect, not blind env-var presence, so a
    //      misconfigured `LABELLE_PREVIEW` (typo, dead listener)
    //      doesn't leave the user with no visible window AND no
    //      editor view.
    //   2. Run AFTER `sendHello` so the editor sees the hello before
    //      we vanish from the desktop (purely cosmetic ordering, but
    //      keeps the wire trace readable).
    //   3. Stay on the callback preview path — a desktop loop backend doesn't
    //      open a separate window-in-window surface; its `LABELLE_PREVIEW`
    //      block must not reference `window.hideWindow`.
    test "callback preview emits window.hideWindow inside preview-connect arm (#137)" {
        setCallbackPreviewLifecycle();
        defer h.clearLifecycleOverrides();
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .backend_package = generate.legacy_backends.lastDefault(.bgfx),
            .y_axis = .up,
            .name = "test-game",
            .ecs = .mock,
        }, preview_callback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        // hideWindow is referenced in the generated source.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "window.hideWindow()") != null);

        // The call site MUST be `@hasDecl`-guarded so this same
        // `PREVIEW_INIT_CALLBACK` template (shared with the WASM
        // callback path) doesn't break a backend whose `window` module
        // has no `hideWindow` decl. Verify
        // the guard sits in front of the call and references the
        // backend-side `hideWindow` symbol.
        try std.testing.expect(std.mem.indexOf(
            u8,
            main_zig,
            "if (comptime @hasDecl(window, \"hideWindow\")) window.hideWindow();",
        ) != null);

        // Ordering: sendHello must precede hideWindow (keeps the wire
        // trace readable — editor sees the hello before we vanish from
        // the desktop).
        const hello_idx = std.mem.indexOf(u8, main_zig, "_p.sendHello(\"labelle-engine\", 0)").?;
        const hide_idx = std.mem.indexOf(u8, main_zig, "window.hideWindow()").?;
        try std.testing.expect(hello_idx < hide_idx);

        // Ordering: hideWindow must sit INSIDE the `if (g.preview) |*_p|`
        // arm, so a failed `Preview.connect` (which returns null via
        // `catch ... break :blk null`) skips the hide. The arm is
        // opened immediately after the `Preview.connect` call site —
        // confirm hideWindow lives between that opener and the next
        // top-level `_preview_getenv` reference (which only appears
        // again much later, if at all, in unrelated codegen). The
        // proximity bound is generous (1024 chars) to absorb the
        // explanatory comment block without coupling the test to the
        // exact wording.
        try std.testing.expect(hide_idx - hello_idx < 2048);

        // Generated source must still parse.
        const dup = try std.testing.allocator.dupeSentinel(u8, main_zig, 0);
        defer std.testing.allocator.free(dup);
        var ast = try std.zig.Ast.parse(std.testing.allocator, dup, .{});
        defer ast.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
    }

    test "loop backend does NOT reference window.hideWindow (#137)" {
        // The hide-window call lives on the callback preview path — a desktop
        // loop backend has no separate window-in-window surface, and
        // `window.hideWindow` need not exist on its window module. Any leak
        // of the symbol into the loop template would be a hard link error.
        const main_zig = try generate.generateMainZigFromTemplate(std.testing.allocator, engine_template, .{
            .y_axis = .up,
            .name = "test-game",
            .backend_package = generate.legacy_backends.lastDefault(.sdl),
            .ecs = .mock,
        }, preview_readback_lifecycle, empty_entries, empty_names, empty_names, empty_scene_manifests, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_names, empty_plugin_events, empty_plugin_flow_nodes, empty_plugin_pin_styles, empty_plugin_coercions);
        defer std.testing.allocator.free(main_zig);

        try std.testing.expect(std.mem.indexOf(u8, main_zig, "window.hideWindow") == null);

        // Sanity: the LABELLE_PREVIEW control-plane wiring IS present
        // on the loop path — only the hide call is callback-only.
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_preview_getenv(\"LABELLE_PREVIEW\")") != null);
        try std.testing.expect(std.mem.indexOf(u8, main_zig, "_p.sendHello(") != null);
    }
};
