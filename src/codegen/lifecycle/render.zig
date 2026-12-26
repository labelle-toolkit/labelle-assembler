//! Backend-dispatched lifecycle section render for the generated
//! `main.zig` — the `{{lifecycle}}` scalar.
//!
//! Extracted from `main_template.zig`'s orchestrator (labelle-assembler
//! file-size refactor). This is the stateful block: it renders the
//! per-backend lifecycle (bgfx-android / wasm callback paths + the loop
//! path for sdl / bgfx-desktop / wgpu)
//! by feeding the backend `lifecycle_tmpl` to `tpl.render` with the
//! per-target hole set.
//!
//! State threaded from the orchestrator:
//!   - `cfg`, `allocator` — read off `self` (Codegen).
//!   - `lifecycle_tmpl` — the backend's lifecycle template text.
//!   - `hooks_init` — the already-rendered `hooks_init_block` scalar
//!     (the loop/callback templates re-embed it).
//!   - `loop_style_ovr` — the manifest-driven run-loop override
//!     (assembler#378). Passed by value so this module stays decoupled
//!     from the orchestrator's `threadlocal` (avoids an import cycle).
//!
//! The lifecycle builders this calls (`buildGuiDrawCode`,
//! `buildCallbackInitCode`, `buildCallbackCleanupCode`, `buildSetupCode`) are themselves mixin
//! methods on the same `Codegen`, dispatched through `self`. Pure move:
//! every `tpl.render` hole set + concat order is byte-identical to the
//! inline section it replaces.

const std = @import("std");
const builtin = @import("builtin");
const tpl = @import("../../template.zig");
const config = @import("../../config.zig");
const legacy_backends = @import("../../legacy_backends.zig");
const manifest_v2 = @import("../manifest_v2.zig");
const immersive = @import("immersive.zig");

/// Which Android registration seam a callback lifecycle wires (assembler#501).
///   - `bgfx_shell`: the bgfx NativeActivity shell register + immersive hook.
///   - `none`: no Android registration (third-party desktop callbacks have
///     none).
const AndroidRegister = enum { none, bgfx_shell };

/// The fixed, assembler-computed shape of a callback lifecycle (assembler#501).
/// For the six built-ins it is derived from the existing enum predicates
/// (byte-identical behavior); for a declared third-party callback backend it is
/// computed from the manifest `.platforms.<p>.lifecycle` declaration. Every
/// callback template hole is then a value keyed on this shape, rendered through
/// ONE `tpl.render` call (the superset-hole collapse of the former three).
const LifecycleShape = struct {
    /// Emit `var runner: Runner = undefined;` at module scope.
    runner: bool,
    /// Emit the `{{cleanup_code}}` callback body (`buildCallbackCleanupCode`).
    cleanup: bool,
    android: AndroidRegister,
};

/// Fills the `{{preview_setup}}`, `{{preview_heartbeat}}` and
/// `{{preview_readback}}` holes. The socket preview was removed (#1068), but
/// published backends still have the holes in their entry templates, and
/// `tpl.render` leaves an unfilled hole in the output as it is.
const retired_preview_hole = "";

/// `{{android_backend_register}}` body for the bgfx-Android `android_main`
/// (the hole keeps its name: labelle-bgfx's `templates/android.txt` uses it).
/// Hands the bgfx shell's `ANativeActivity*` getter to core's generic
/// Android seam, `engine.core.android.setNativeActivityProvider`
/// (labelle-core#89), which `core.android.nativeActivity()` reads: the
/// immersive hook below and plugins such as labelle-gamepad's Android
/// source. Emitted in `android_main` BEFORE `run()`, so the provider is set
/// before the first `onWindowFocusChanged` (the immersive re-hide path) and
/// before any plugin's setup.
///
/// It no longer registers the deprecated `AndroidBackendContext`
/// (`core.registerAndroidBackend`), which labelle-core v4 deletes
/// (labelle-assembler#1001, labelle-core#90). bgfx's `backendContext()` is
/// used only for its activity getter, and only while bgfx still has it: from
/// labelle-bgfx#303 on, the platform provider sets the activity provider
/// itself and this emits nothing that runs. `core.android` needs
/// labelle-core >= 3.1.0. Every bgfx this assembler accepts is >= 0.56.0,
/// and those floor core >= 3.2.0 (`version_floors.zig`); an older bgfx is
/// refused before generate, because its manifest still declares the removed
/// gamepad options (`removed_gamepad.zig`, BackendManifestPredatesGamepadPlugin).
const BGFX_ANDROID_BACKEND_REGISTER =
    \\    // Hand the bgfx shell's ANativeActivity getter to core's generic
    \\    // Android seam (labelle-core#89): `core.android.nativeActivity()`
    \\    // serves the immersive hook and plugins (labelle-gamepad's Android
    \\    // source). Runs once, before the loop. Only while the bgfx adapter
    \\    // still exposes `backendContext()`: a newer bgfx (labelle-bgfx#303)
    \\    // sets the provider itself. See labelle-assembler#1001.
    \\    {
    \\        const labelle_backend_input = @import("backend_input");
    \\        if (comptime @hasDecl(labelle_backend_input, "android")) {
    \\            if (comptime @hasDecl(labelle_backend_input.android, "backendContext")) {
    \\                engine.core.android.setNativeActivityProvider(labelle_backend_input.android.backendContext().get_native_activity);
    \\            }
    \\        }
    \\    }
    \\
;

/// Mixin factory for `Codegen`. Reads `cfg`, `allocator` from `self` and
/// dispatches the lifecycle builders (`buildGuiDrawCode`, etc.) through
/// `self` too.
pub fn Mixin(comptime Self: type) type {
    return struct {
        /// Render the `{{lifecycle}}` scalar into `w`. `loop_style_ovr`
        /// is the manifest-driven run-loop override (null keeps the
        /// enum-based selection).
        pub fn renderLifecycle(
            self: *Self,
            w: anytype,
            lifecycle_tmpl: []const u8,
            hooks_init: []const u8,
            loop_style_ovr: ?manifest_v2.BackendManifestV2.PlatformEntry.LoopStyle,
            /// Manifest-declared callback-lifecycle blocks (assembler#501).
            /// Non-null lifts the callback-external rejection AND drives the
            /// shape for a genuine third-party (non-enum-tag) callback backend.
            /// Passed by value (like `loop_style_ovr`) so this module stays
            /// decoupled from the orchestrator's `threadlocal`.
            lifecycle_ovr: ?manifest_v2.BackendManifestV2.PlatformEntry.Lifecycle,
        ) !void {
            const allocator = self.allocator;
            const cfg = self.cfg;
            const bw = w;

            // The plugins tick block: the always-run plugin phase
            // (engine#957 `frameBegin`: every frame, paused or not, real
            // dt), then runner + plugin systems inside the `scaled_dt > 0`
            // gate, then the event dispatch and the profiling pointers.
            // `frameBegin` is guarded by `@hasDecl` so the generated main
            // still compiles against an engine that predates the phase.
            const plugins_tick_head =
                "        if (comptime @hasDecl(PluginSystems, \"frameBegin\")) PluginSystems.frameBegin(&g, dt);\n" ++
                "        const scaled_dt = dt * g.time_scale;\n" ++
                "        if (scaled_dt > 0) {\n" ++
                "            runner.tick(&g, scaled_dt);\n" ++
                "            PluginSystems.tick(&g, scaled_dt);\n" ++
                "            PluginSystems.postTick(&g, scaled_dt);\n" ++
                "        }\n";
            const plugins_tick_tail =
                "        g.dispatchEvents();\n" ++
                "        // Update profiling pointers (debug only)\n" ++
                "        if (comptime @TypeOf(runner).profiling_enabled) {\n" ++
                "            g.script_profile_ptr = @ptrCast(@alignCast(&runner.profile));\n" ++
                "            g.script_profile_count = @TypeOf(runner).script_count;\n" ++
                "        }\n" ++
                "        if (comptime PluginSystems.profiling_enabled) {\n" ++
                "            g.plugin_profile_ptr = @ptrCast(@alignCast(&PluginSystems.plugin_profile));\n" ++
                "            g.plugin_profile_count = PluginSystems.plugin_system_count;\n" ++
                "        }\n";
            const tick_code: []const u8 = if (cfg.plugins.len > 0)
                plugins_tick_head ++ plugins_tick_tail
            else
                "        const scaled_dt = dt * g.time_scale;\n" ++
                    "        if (scaled_dt > 0) {\n" ++
                    "            runner.tick(&g, scaled_dt);\n" ++
                    "        }\n" ++
                    "        g.dispatchEvents();\n" ++
                    "        if (comptime @TypeOf(runner).profiling_enabled) {\n" ++
                    "            g.script_profile_ptr = @ptrCast(@alignCast(&runner.profile));\n" ++
                    "            g.script_profile_count = @TypeOf(runner).script_count;\n" ++
                    "        }\n";

            // `labelle run --scene=<name>` (assembler#751): switch to the
            // requested scene once its assets allow it. FIRST in the frame and
            // OUTSIDE the scaled_dt gate, so a game that boots paused (or whose
            // initial state has time_scale 0) still gets there. The helper it
            // calls is emitted by the JSONC scene block under the same
            // predicate, so the call never names a missing function.
            const requested_scene_tick =
                "        // `labelle run --scene=<name>` (labelle-assembler#751).\n" ++
                "        honourRequestedScene(&g);\n";
            const emit_scene_hook = self.emitsRequestedSceneHook();
            const tick_code_final: []const u8 = if (emit_scene_hook)
                try std.mem.concat(allocator, u8, &.{ requested_scene_tick, tick_code })
            else
                tick_code;
            defer if (emit_scene_hook) allocator.free(tick_code_final);

            const gui_draw_code = try self.buildGuiDrawCode();
            defer allocator.free(gui_draw_code);

            var w_buf: [16]u8 = undefined;
            var h_buf: [16]u8 = undefined;
            var fps_buf: [16]u8 = undefined;
            const w_str = std.mem.print(&w_buf, "{d}", .{cfg.width}) catch unreachable;
            const h_str = std.mem.print(&h_buf, "{d}", .{cfg.height}) catch unreachable;
            const fps_str = std.mem.print(&fps_buf, "{d}", .{cfg.target_fps}) catch unreachable;

            const hidden_setup: []const u8 = if (cfg.hidden)
                "    window.setConfigFlags(.{ .window_hidden = true });\n"
            else
                "";

            // Manifest-driven run-loop splice (assembler#378, #461): callback-vs-
            // loop is resolved from the backend manifest's `loop_style` (DATA), not
            // a `cfg.backend` enum branch. For bgfx-desktop the manifest declares
            // `.loop` → callback false (the desktop `while (!shouldQuit())` path);
            // for bgfx-android it declares `.callback` → true.
            // WASM is the one platform that ALWAYS forces the callback lifecycle
            // (Emscripten owns the main loop), independent of any backend: it is
            // the fall-through when no manifest `loop_style` is supplied.
            //
            // bgfx-on-Android (#303) inverts its desktop loop into the same
            // init/frame callback shape wasm uses — its NativeActivity shell
            // (`backends/bgfx/src/android_app.zig`) owns the event+frame loop and
            // calls back into the game per-frame — so its manifest declares
            // `.callback`; the resulting callback shape uses a module-scope
            // `g`/`runner` + void-safe `init_code` via `buildCallbackInitCode`
            // rather than the procedural loop path the bgfx DESKTOP template uses.
            //
            // With the enum/v1 codegen path deleted (#461), the run-loop style is
            // DATA: the manifest `loop_style` (`loop_style_ovr`) decides callback
            // vs loop for every backend. WASM is the one platform that ALWAYS
            // forces the callback lifecycle (Emscripten owns the main loop),
            // independent of any backend — it is the fall-through when no manifest
            // `loop_style` is supplied.
            const use_callback_lifecycle = if (loop_style_ovr) |ls|
                ls == .callback
            else
                cfg.platform == .wasm;

            // A callback-style EXTERNAL backend is only safe where the callback
            // dispatch below has a real shape for it. Two data signals supply one:
            //
            // WASM (bgfx-wasm epic labelle-bgfx#8): the callback `else` branch
            // below is the GENERIC emscripten `emscripten_set_main_loop` path.
            // Official labelle-bgfx and labelle-wgpu releases from before they
            // declared `.platforms.wasm.lifecycle` (bgfx 0.62.0, wgpu 0.10.0)
            // use it undeclared, known by repo (`legacy_backends`). Any other
            // backend declares it, so it never inherits that wiring against
            // an unvalidated template.
            //
            // A DECLARED callback backend (assembler#501/#461) is handled by the
            // manifest signal: its `.platforms.<p>.lifecycle` (surfaced as
            // `lifecycle_ovr`) names the assembler-known blocks its entry template
            // consumes, so the shape below has a real value to render. This is the
            // primary signal for a built-in callback backend too, now that
            // production bgfx declares its shape in its v2 manifest.
            // An UNDECLARED callback external stays rejected — the fail-fast is the
            // safety property.
            const callback_dispatch_handled =
                lifecycle_ovr != null or
                (cfg.platform == .wasm and legacy_backends.of(cfg.backend_package) != null);
            if (use_callback_lifecycle and !callback_dispatch_handled) {
                // Silenced under test (the Zig test runner fails any test that
                // emits a `std.log.err`, even when the error is the asserted
                // outcome — see env.zig's HOME-missing log for the same gate).
                // The returned error is the hard signal; this is the human hint.
                if (!builtin.is_test) {
                    std.log.err(
                        "labelle-assembler: external backend '{s}' declares a callback run-loop " ++
                            "(loop_style = .callback) but does NOT declare its lifecycle blocks — " ++
                            "add `.platforms.<platform>.lifecycle` to its backend.manifest.v2.zon so " ++
                            "codegen knows which callback blocks its entry template consumes " ++
                            "(assembler#501). Loop-style external backends need no such declaration.",
                        .{cfg.backendName()},
                    );
                }
                return error.ExternalCallbackBackendUnsupported;
            }

            if (use_callback_lifecycle) {
                // The fixed shape of this callback lifecycle (assembler#501/#461).
                // For production the shape is selected by DATA — the manifest
                // `.platforms.<p>.lifecycle` declaration (`lifecycle_ovr`): the
                // built-in bgfx v2 manifest declares its FULL shape (including the
                // privileged `android_register = .bgfx_shell`), and an
                // unprivileged third-party callback backend declares only the safe
                // flags (its android register defaults to none). The privileged value
                // is namespace-gated at manifest validation
                // (`backend_registry.assertLifecyclePrivilege`), so a
                // non-`labelle.*` provider can never reach the backend-private
                // shell block here. The first-party WASM fall-through (no
                // manifest `.lifecycle` — the generic emscripten
                // `emscripten_set_main_loop` else-path) has a hard-coded shape:
                // module-scope runner, no backend-specific holes. Every callback
                // hole below is a value keyed on this shape, rendered through ONE `tpl.render`.
                const shape: LifecycleShape = if (lifecycle_ovr) |decl|
                    .{
                        .runner = decl.runner_module_var,
                        .cleanup = decl.cleanup_callback,
                        .android = switch (decl.android_register) {
                            .none => .none,
                            .bgfx_shell => .bgfx_shell,
                        },
                    }
                else
                    // First-party wasm (no manifest `.lifecycle`): the generic
                    // emscripten callback else-path — module-scope runner,
                    // no backend-specific holes.
                    .{ .runner = true, .cleanup = false, .android = .none };

                // The bgfx-Android NativeActivity shell shape (formerly a
                // per-backend enum predicate): now a fact of the resolved shape
                // (`android_register = .bgfx_shell`), used below to pick the shell
                // platform/entry comments.
                const is_bgfx_shell = shape.android == .bgfx_shell;

                // Module-scope `runner` decl — needed by every callback-path
                // backend whose `init_code` ASSIGNS `runner = Runner.init(...)`
                // (bgfx-android splits init from the per-frame tick, so the runner can't be an init-scope
                // local like the loop path).
                const module_vars: []const u8 = if (shape.runner) "var runner: Runner = undefined;\n" else "";
                const init_code = try self.buildCallbackInitCode();
                defer allocator.free(init_code);

                const platform_comment: []const u8 = if (is_bgfx_shell)
                    "Android: the bgfx NativeActivity shell (android_app.zig) drives the lifecycle"
                else switch (cfg.platform) {
                    .wasm => "WASM: Emscripten drives the main loop via callbacks",
                    .android, .desktop => "",
                };
                const entry_comment: []const u8 = if (is_bgfx_shell)
                    "Android entry — the game owns android_main; the bgfx shell runs the loop"
                else switch (cfg.platform) {
                    .wasm => "WASM entry — Emscripten drives the main loop via callbacks",
                    .android, .desktop => "",
                };

                // ── Callback lifecycle holes (assembler#501) ──────────────
                // Every hole is a value keyed on `shape`; the superset is
                // rendered through ONE `tpl.render`. Holes a given entry
                // template does not declare are harmlessly ignored (unknown
                // struct keys); a shape must fill every hole its template DOES
                // declare (`tpl.render` leaves truly-absent holes verbatim).

                const cleanup_code: []const u8 = if (shape.cleanup) try self.buildCallbackCleanupCode() else "";
                defer if (shape.cleanup) allocator.free(cleanup_code);

                // bgfx-on-Android registration seam (#310 Stage 4) + immersive
                // hook — only the bgfx_shell android shape emits them. The bgfx
                // shell chains `onWindowFocusChanged` (a UI-thread framework
                // callback) and invokes labelle-android's UI-thread system-bar
                // hide (`immersive.zig`, `applyUiThread`). See
                // backends/bgfx/src/android_app.zig.
                const android_backend_register: []const u8 = if (shape.android == .bgfx_shell) BGFX_ANDROID_BACKEND_REGISTER else "";
                const immersive_register: []const u8 = if (shape.android == .bgfx_shell)
                    immersive.snippet(cfg, .bgfx_callback)
                else
                    "";

                // ONE render for every callback shape — the superset-hole
                // collapse of the former three per-branch `tpl.render` calls
                // (assembler#501). `init_code` doubles as `setup_code` (the wasm
                // else-path's hole spelling); each template consumes only the
                // holes it declares.
                try tpl.render(lifecycle_tmpl, .{
                    .module_vars = module_vars,
                    .width = w_str,
                    .height = h_str,
                    .title = cfg.title,
                    .fps = fps_str,
                    .init_code = init_code,
                    .setup_code = init_code,
                    .tick_code = tick_code_final,
                    .gui_draw_code = gui_draw_code,
                    .cleanup_code = cleanup_code,
                    .platform_comment = platform_comment,
                    .entry_comment = entry_comment,
                    .hidden_setup = hidden_setup,
                    .hooks_init_block = hooks_init,
                    .preview_setup = retired_preview_hole,
                    .preview_heartbeat = retired_preview_hole,
                    .android_backend_register = android_backend_register,
                    .immersive_register = immersive_register,
                }, bw);
            } else {
                const setup_code = try self.buildSetupCode();
                defer allocator.free(setup_code);

                try tpl.render(lifecycle_tmpl, .{
                    .width = w_str,
                    .height = h_str,
                    .title = cfg.title,
                    .fps = fps_str,
                    .setup_code = setup_code,
                    .tick_code = tick_code_final,
                    .gui_draw_code = gui_draw_code,
                    .hidden_setup = hidden_setup,
                    .hooks_init_block = hooks_init,
                    .module_vars = "",
                    .preview_setup = retired_preview_hole,
                    .preview_heartbeat = retired_preview_hole,
                    .preview_readback = retired_preview_hole,
                }, bw);
            }
        }
    };
}
