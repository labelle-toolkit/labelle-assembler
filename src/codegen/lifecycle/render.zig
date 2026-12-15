//! Backend-dispatched lifecycle section render for the generated
//! `main.zig` — the `{{lifecycle}}` scalar.
//!
//! Extracted from `main_template.zig`'s orchestrator (labelle-assembler
//! file-size refactor). This is the stateful block: it renders the
//! per-backend lifecycle (raylib-wasm / bgfx-android / wasm callback
//! paths + the loop path for raylib-desktop / sdl / bgfx-desktop / wgpu)
//! by feeding the backend `lifecycle_tmpl` to `tpl.render` with the
//! per-target hole set. Preview-mode wiring (GL/D3D11/Metal readback,
//! heartbeat, input dispatch) is concatenated into the relevant holes.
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
const preview = @import("../preview.zig");
const manifest_v2 = @import("../manifest_v2.zig");
const immersive = @import("immersive.zig");

/// Which preview-mode wiring a callback lifecycle emits (assembler#501). The
/// three callback branches used to hard-code this; it is now a computed value.
///   - `callback_basic`: the generic emscripten INIT/HEARTBEAT callbacks the
///     raylib/bgfx wasm else-path fills (backend-agnostic).
///   - `none`: no preview wiring (bgfx-android, declared third-party callback).
const CallbackPreview = enum { none, callback_basic };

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
    /// `{{module_vars}}` input dispatch is the imgui-conditional variant
    /// (else the safe no-op stub). bgfx-android uses the conditional
    /// variant; wasm/third-party use the stub.
    imgui_dispatch: bool,
    preview: CallbackPreview,
    android: AndroidRegister,
};

const PREVIEW_HELPERS = preview.PREVIEW_HELPERS;
const PREVIEW_READBACK_HELPERS = preview.PREVIEW_READBACK_HELPERS;
const PREVIEW_LOOP_SETUP = preview.PREVIEW_LOOP_SETUP;
const PREVIEW_READBACK_SETUP = preview.PREVIEW_READBACK_SETUP;
const PREVIEW_HEARTBEAT_LOOP = preview.PREVIEW_HEARTBEAT_LOOP;
const PREVIEW_INPUT_DISPATCH = preview.PREVIEW_INPUT_DISPATCH;
const PREVIEW_INPUT_DISPATCH_STUB = preview.PREVIEW_INPUT_DISPATCH_STUB;
const PREVIEW_READBACK_LOOP = preview.PREVIEW_READBACK_LOOP;
const PREVIEW_INIT_CALLBACK = preview.PREVIEW_INIT_CALLBACK;
const PREVIEW_HEARTBEAT_CALLBACK = preview.PREVIEW_HEARTBEAT_CALLBACK;

/// `{{android_backend_register}}` body for the bgfx-Android `android_main`
/// hole (#310 Stage 4). Registers the bgfx backend's Android JNI seam with
/// core ONCE at startup — emitted in `android_main` BEFORE `run()`, so it
/// runs before the event loop starts and therefore before the first
/// `onWindowFocusChanged` (the immersive re-hide path) AND before the first
/// gamepad poll. (It previously sat in `gameInit`, which the shell fires on
/// the first INIT_WINDOW *inside* the loop — that runs after the window's
/// first focus event, so the launch immersive hide found no context
/// registered and no-op'd. Moving it ahead of `run` fixes the launch hide.)
/// Core's gamepad source + the engine's immersive mode then reach the
/// running ANativeActivity / InputManager through the bgfx adapter's
/// `AndroidBackendContext` instead of linking any backend symbol directly.
/// Emitted unconditionally on bgfx-Android (gamepad detection needs it even
/// when immersive mode is off).
const BGFX_ANDROID_BACKEND_REGISTER =
    \\    // Register the bgfx Android backend seam with core (labelle-core#310):
    \\    // core's gamepad source and the engine's immersive mode reach the
    \\    // running ANativeActivity / InputManager JNI glue through this context
    \\    // instead of linking any backend symbol directly. Runs once at startup,
    \\    // before the first frame polls the gamepad source. The context comes
    \\    // from the bgfx backend adapter surfaced as `backend_input.android`;
    \\    // `engine.core` is labelle-engine's re-export of labelle-core. See
    \\    // backends/bgfx/src/android.zig.
    \\    engine.core.registerAndroidBackend(@import("backend_input").android.backendContext());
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

            // ── Editor-preview splice (labelle-studio Play mode, wasm-only) ──
            // When the assembler ran an editor-preview generation
            // (LABELLE_EDITOR_PREVIEW=1 / --editor-preview; `generate`
            // normalizes it off for every non-wasm platform), the backend's
            // wasm template must declare ALL THREE editor holes so the
            // generated main binds `engine.editor_api` AND gates the sim AND
            // runs the per-frame sync. All-or-nothing (#526 review,
            // CodeRabbit Major + codex P2): `tpl.render` silently drops
            // values for holes a template doesn't declare, so a PARTIAL hole
            // set would generate a syntactically broken main.zig (sim gate
            // opened but never closed) or a silently un-gated one (bind
            // without the sim gate / frame sync) — the error names exactly
            // which hole(s) are missing. Templates with NO holes get the
            // same upgrade-hint error: silently emitting a non-editor build
            // would leave the studio's Play mode connecting to a game it
            // cannot drive. Non-preview generations fill the holes EMPTY,
            // which reproduces the pre-preview bytes exactly (hole placement
            // in the template is chosen for that; goldens lock it).
            const editor_preview_on = cfg.editor_preview and cfg.platform == .wasm;
            const has_editor_bind = std.mem.indexOf(u8, lifecycle_tmpl, "{{editor_bind}}") != null;
            const has_editor_sim_open = std.mem.indexOf(u8, lifecycle_tmpl, "{{editor_sim_open}}") != null;
            const has_editor_sim_close = std.mem.indexOf(u8, lifecycle_tmpl, "{{editor_sim_close}}") != null;
            if (editor_preview_on and !(has_editor_bind and has_editor_sim_open and has_editor_sim_close)) {
                // Silenced under test — the Zig test runner fails any test
                // emitting `std.log.err`, even when the error is the asserted
                // outcome (same gate as the callback-external rejection below).
                if (!builtin.is_test) {
                    std.log.err(
                        "labelle-assembler: editor-preview build requested (LABELLE_EDITOR_PREVIEW) but " ++
                            "backend '{s}' ships a wasm template missing editor hole(s):{s}{s}{s} — all three " ++
                            "are required (a partial set would generate a broken or un-gated main.zig). " ++
                            "Upgrade the backend package (labelle-bgfx >= 0.6.1) or build without editor preview",
                        .{
                            cfg.backendName(),
                            if (has_editor_bind) "" else " {{editor_bind}}",
                            if (has_editor_sim_open) "" else " {{editor_sim_open}}",
                            if (has_editor_sim_close) "" else " {{editor_sim_close}}",
                        },
                    );
                }
                return error.EditorPreviewUnsupportedByBackend;
            }
            const editor_bind: []const u8 = if (editor_preview_on) preview.EDITOR_PREVIEW_BIND else "";
            const editor_sim_open: []const u8 = if (editor_preview_on) preview.EDITOR_PREVIEW_SIM_OPEN else "";
            const editor_sim_close: []const u8 = if (editor_preview_on) preview.EDITOR_PREVIEW_SIM_CLOSE else "";

            // Scripting module-scope decls (labelle-assembler#593), appended
            // to `{{module_vars}}` on both lifecycle paths: the plugin-module
            // alias the embedded-script registrations call through, plus the
            // `scripting_enabled` flag backend templates gate their
            // `script_contract.bind` touchpoint on — the generated-flag half
            // of the fullscreen-style double `@hasDecl` (the engine half is
            // `@hasDecl(engine, "script_contract")`). Empty for a splice-less
            // project, so `module_vars` stays byte-identical.
            const scripting_decls: []const u8 = if (self.scripting) |s|
                try allocator.print(
                    "// Scripting language plugin (labelle-assembler#593): the module the\n" ++
                        "// embedded-script registrations feed, plus the enabled flag backend\n" ++
                        "// templates gate their `script_contract` bind touchpoint on.\n" ++
                        "const scripting = @import(\"{s}\");\n" ++
                        "pub const scripting_enabled = true;\n",
                    .{s.plugin_name},
                )
            else
                "";
            defer if (self.scripting != null) allocator.free(scripting_decls);

            // The plugins tick block, split at the scripting seams (labelle-
            // assembler#593): the scripting variant splices the VM tick
            // inside the scaled_dt gate (see `scripting_vm_tick` below) and
            // the `script_contract.drainEvents` tap between the plugin ticks and
            // `g.dispatchEvents()` — the engine contract's load-bearing
            // "AFTER tick, BEFORE dispatchEvents" ordering (the tap copies
            // subscribed events out of the SAME buffer dispatchEvents then
            // consumes; after dispatch it would see an emptied buffer). The
            // tap sits OUTSIDE the `scaled_dt > 0` gate on purpose: it must
            // run exactly once per frame (it also recycles the
            // `labelle_event_emit` payload arenas), and a paused game still
            // dispatches buffered events the scripts subscribed to. Gated on
            // `@hasDecl(engine, "script_contract")` so an engine predating
            // the contract still builds (the assembler only emits the line
            // when the scripting plugin is attached, so the flag side of the
            // backend templates' double-gate is the emission itself).
            const plugins_tick_gate_open =
                "        const scaled_dt = dt * g.time_scale;\n" ++
                "        if (scaled_dt > 0) {\n" ++
                "            runner.tick(&g, scaled_dt);\n" ++
                "            PluginSystems.tick(&g, scaled_dt);\n" ++
                "            PluginSystems.postTick(&g, scaled_dt);\n";
            const plugins_tick_gate_close = "        }\n";
            const plugins_tick_head = plugins_tick_gate_open ++ plugins_tick_gate_close;
            // The language-script VM tick (the scripting plugin's
            // `Controller.tick`: stamp dt → dispatch the event inbox → run
            // every registered script's `update(dt)`). Emitted by the SPLICE,
            // not discovered: the plugin deliberately ships no `Systems`
            // (there is no per-game state to schedule) and the generic
            // `PluginControllers` dispatcher wires only setup/deinit — so
            // without this line no machinery ever advances the VM and every
            // language script would silently freeze after init. Sits INSIDE
            // the `scaled_dt > 0` gate, after the plugin systems, so language
            // scripts pause with the game exactly like Zig scripts; the drain
            // below still runs every frame regardless.
            const scripting_vm_tick =
                "            // Language-script VM tick (labelle-assembler#593): dispatch the\n" ++
                "            // event inbox + run each registered script's update(dt). Spliced\n" ++
                "            // explicitly — the scripting plugin ships no `Systems`, and the\n" ++
                "            // PluginControllers dispatcher wires only setup/deinit. Inside\n" ++
                "            // the scaled_dt gate so language scripts pause with the game.\n" ++
                "            scripting.Controller.tick(&g, scaled_dt);\n";
            const scripting_drain =
                "        // Script event tap (Script Runtime Contract, labelle-engine#749):\n" ++
                "        // copy this frame's buffered events into the language scripts'\n" ++
                "        // inbox AFTER the plugin ticks (the scripts have emitted), BEFORE\n" ++
                "        // dispatchEvents (which consumes the buffer). Exactly once per\n" ++
                "        // frame, even at time_scale == 0 — the drain is also the arena\n" ++
                "        // maintenance point. Folds away on engines predating the contract.\n" ++
                "        if (comptime @hasDecl(engine, \"script_contract\")) {\n" ++
                "            engine.script_contract.drainEvents(&g);\n" ++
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
            // Dev-mode hot-reload wall-clock pump (labelle-scripting#51):
            // emitted BEFORE (and outside) the `scaled_dt > 0` gate — the
            // gate is exactly why hot reload froze on a paused game: at
            // `time_scale == 0` the plugin's `Controller.tick` (whose
            // internal pump was the only pump) is never called at all.
            // `pumpFrame` is wall-clock throttled inside the plugin (~4 Hz
            // of REAL time), so calling it every frame is cheap. Triple
            // comptime gate: Debug-only (the same dev-vs-ship signal as the
            // watch splice), `hot_reload` present (plugin >= v0.12.0), and
            // `pumpFrame` present (plugin >= v0.13.0 — on older plugins the
            // line folds away and the tick-counted pump inside
            // Controller.tick keeps the pre-#51 behavior). Desktop only,
            // mirroring the watch splice's platform gate — no other
            // platform ever registers a watch root.
            const scripting_pump =
                "        // Dev-mode hot-reload pump (labelle-scripting#51): OUTSIDE the\n" ++
                "        // scaled_dt gate so live-editing while paused (time_scale == 0)\n" ++
                "        // still reloads; wall-clock throttled inside the plugin. Folds\n" ++
                "        // out of release builds and away on plugins predating pumpFrame.\n" ++
                "        if (comptime (@import(\"builtin\").mode == .debug and @hasDecl(scripting, \"hot_reload\") and @hasDecl(scripting.hot_reload, \"pumpFrame\"))) {\n" ++
                "            _ = scripting.hot_reload.pumpFrame();\n" ++
                "        }\n";
            const scripting_tick_code =
                plugins_tick_gate_open ++ scripting_vm_tick ++ plugins_tick_gate_close ++ scripting_drain ++ plugins_tick_tail;
            const tick_code: []const u8 = if (cfg.plugins.len > 0 and self.scripting != null)
                (if (cfg.platform == .desktop)
                    scripting_pump ++ scripting_tick_code
                else
                    scripting_tick_code)
            else if (cfg.plugins.len > 0)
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
            // below is the GENERIC emscripten `emscripten_set_main_loop` path —
            // it fills only backend-agnostic template holes, and the wasm shape
            // (loop callback, `g.tick`, no module-scope runner) is shipped by the
            // backend's OWN `templates/wasm.txt`. So any FIRST-PARTY (enum-tag-
            // backed) external backend on wasm — raylib, bgfx — is safe
            // through it. What stays rejected is a genuine THIRD-PARTY callback
            // backend named only by string (`cfg.backend` at its `.raylib`
            // default, `backendName()` != the tag): `isEnumTagBacked()` is false
            // for it, so it never inherits the raylib-shaped wasm wiring against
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
                (cfg.platform == .wasm and cfg.isEnumTagBacked());
            if (use_callback_lifecycle and cfg.isExternal() and !callback_dispatch_handled) {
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
                // flags (its preview/android default to none). The privileged value
                // is namespace-gated at manifest validation
                // (`backend_registry.assertLifecyclePrivilege`), so a
                // non-`labelle.*` provider can never reach the backend-private
                // shell block here. The first-party WASM fall-through (no
                // manifest `.lifecycle` — the generic emscripten
                // `emscripten_set_main_loop` else-path) has a hard-coded shape:
                // module-scope runner, INIT/HEARTBEAT preview callbacks, no
                // backend-specific holes. Every callback hole below is a value keyed
                // on this shape, rendered through ONE `tpl.render`.
                const shape: LifecycleShape = if (lifecycle_ovr) |decl|
                    .{
                        .runner = decl.runner_module_var,
                        .cleanup = decl.cleanup_callback,
                        .imgui_dispatch = decl.imgui_dispatch,
                        .preview = switch (decl.preview) {
                            .none => .none,
                            .callback_basic => .callback_basic,
                        },
                        .android = switch (decl.android_register) {
                            .none => .none,
                            .bgfx_shell => .bgfx_shell,
                        },
                    }
                else
                    // First-party wasm (no manifest `.lifecycle`): the generic
                    // emscripten callback else-path — module-scope runner,
                    // INIT/HEARTBEAT preview callbacks, no backend-specific holes.
                    .{ .runner = true, .cleanup = false, .imgui_dispatch = false, .preview = .callback_basic, .android = .none };

                // The bgfx-Android NativeActivity shell shape (formerly a
                // per-backend enum predicate): now a fact of the resolved shape
                // (`android_register = .bgfx_shell`), used below to pick the shell
                // platform/entry comments.
                const is_bgfx_shell = shape.android == .bgfx_shell;

                const is_wasm = cfg.platform == .wasm;

                // Module-scope `runner` decl — needed by every callback-path
                // backend whose `init_code` ASSIGNS `runner = Runner.init(...)`
                // (bgfx-android splits init from the per-frame tick, so the runner can't be an init-scope
                // local like the loop path).
                const runner_decl: []const u8 = if (shape.runner) "var runner: Runner = undefined;\n" else "";
                // PREVIEW_INPUT_DISPATCH emits `extern fn imgui_bridge_mouse_*`
                // symbols, which only exist when the gui plugin is imgui. Gate
                // narrowly on plugin name — other gui plugins (clay, simple-raylib,
                // …) would link-fail on these externs. The stub
                // variant provides safe no-ops for those projects. Only the
                // bgfx-android shape takes the imgui-conditional dispatch;
                // wasm/third-party always take the safe stub.
                const input_dispatch_cb: []const u8 = if (cfg.resolved_gui) |gui|
                    (if (std.mem.eql(u8, gui.name, "imgui")) PREVIEW_INPUT_DISPATCH else PREVIEW_INPUT_DISPATCH_STUB)
                else
                    PREVIEW_INPUT_DISPATCH_STUB;
                const input_dispatch: []const u8 = if (shape.imgui_dispatch) input_dispatch_cb else PREVIEW_INPUT_DISPATCH_STUB;
                const module_vars = try std.mem.concat(allocator, u8, &.{ runner_decl, PREVIEW_HELPERS, input_dispatch, scripting_decls });
                defer allocator.free(module_vars);
                const init_code = try self.buildCallbackInitCode();
                defer allocator.free(init_code);

                const platform_comment: []const u8 = if (is_bgfx_shell)
                    "Android: the bgfx NativeActivity shell (android_app.zig) drives the lifecycle"
                else switch (cfg.platform) {
                    .wasm => "WASM: Emscripten drives the main loop via callbacks",
                    .ios, .android, .desktop => "",
                };
                const entry_comment: []const u8 = if (is_bgfx_shell)
                    "Android entry — the game owns android_main; the bgfx shell runs the loop"
                else switch (cfg.platform) {
                    .wasm => "WASM entry — Emscripten drives the main loop via callbacks",
                    .ios, .android, .desktop => "",
                };

                // ── Callback lifecycle holes (assembler#501) ──────────────
                // Every hole is a value keyed on `shape`; the superset is
                // rendered through ONE `tpl.render`. Holes a given entry
                // template does not declare are harmlessly ignored (unknown
                // struct keys); a shape must fill every hole its template DOES
                // declare (`tpl.render` leaves truly-absent holes verbatim).

                const cleanup_code: []const u8 = if (shape.cleanup) try self.buildCallbackCleanupCode() else "";
                defer if (shape.cleanup) allocator.free(cleanup_code);

                // Preview-mode wiring. The wasm callback-basic shape emits only
                // the generic emscripten INIT/HEARTBEAT callbacks; every other
                // shape emits nothing.
                const preview_setup: []const u8 = if (shape.preview == .callback_basic and !is_wasm) PREVIEW_INIT_CALLBACK else "";
                const preview_heartbeat: []const u8 = switch (shape.preview) {
                    .callback_basic => if (is_wasm) "" else PREVIEW_HEARTBEAT_CALLBACK,
                    .none => "",
                };

                // bgfx-on-Android registration seam (#310 Stage 4) + immersive
                // hook — only the bgfx_shell android shape emits them. The bgfx
                // shell chains `onWindowFocusChanged` (a UI-thread framework
                // callback) and invokes labelle-android's UI-thread system-bar
                // hide (`immersive.zig`); the hook-based `enable` can't work
                // under native_app_glue. See backends/bgfx/src/android_app.zig.
                const android_backend_register: []const u8 = if (shape.android == .bgfx_shell) BGFX_ANDROID_BACKEND_REGISTER else "";
                const immersive_register: []const u8 = if (shape.android == .bgfx_shell)
                    immersive.snippet(cfg, .bgfx_callback)
                else
                    "";

                // ONE render for every callback shape — the superset-hole
                // collapse of the former three per-branch `tpl.render` calls
                // (assembler#501). `init_code` doubles as `setup_code` (the wasm
                // else-path's hole spelling); each template consumes only the
                // holes it declares. `g.preview` is the canonical preview
                // storage — init dials/assigns/seeds the PBO allocator, frame
                // heartbeats + reads back pixels, cleanup tears it down.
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
                    .preview_setup = preview_setup,
                    .preview_heartbeat = preview_heartbeat,
                    .android_backend_register = android_backend_register,
                    .immersive_register = immersive_register,
                    // Editor-preview holes (labelle-studio Play mode). Empty
                    // for every non-preview generation — a template that
                    // declares them then renders byte-identically to its
                    // pre-preview shape. Templates without the holes ignore
                    // the keys entirely.
                    .editor_bind = editor_bind,
                    .editor_sim_open = editor_sim_open,
                    .editor_sim_close = editor_sim_close,
                }, bw);
            } else {
                const setup_code = try self.buildSetupCode();
                defer allocator.free(setup_code);

                // Raylib desktop gets the PBO async-readback block + the GL
                // externs that drive it (labelle-engine#544). The PoC at
                // imgui-preview-poc/src/game.zig is the reference shape.
                // Other loop backends (sdl/bgfx/wgpu) keep an empty readback
                // slot until their per-backend tickets land. raylib WASM
                // takes the callback branch above, so this only fires for
                // raylib desktop.
                // Match on the RESOLVED backend NAME, not `!isExternal()`.
                // Post-#386 flip, `.backend = .raylib` resolves to the external
                // labelle-raylib package (`isExternal()` is now true even for the
                // default raylib), yet labelle-raylib's desktop template STILL
                // carries the `{{preview_setup}}`/`{{preview_readback}}` holes this
                // block fills — so a `!isExternal()` gate emits them EMPTY and the
                // editor preview connects but publishes no frames (the #409 gate,
                // written while raylib was still bundled, over-fired after the
                // flip). `backendName()` is "raylib" for both the (former) bundled
                // build and the tag-matched external default, so the PBO readback
                // fires for raylib desktop either way. A THIRD-PARTY external
                // backend leaves `cfg.backend` at its `.raylib` enum default but
                // resolves a differently-NAMED package, so `backendName()` is NOT
                // "raylib" — it correctly stays on the empty-readback path (the
                // #409 intent: don't emit raylib's PBO readback against a window
                // module with no `preview_pbo`), same as null/sdl/bgfx/wgpu.
                const is_raylib_desktop = std.mem.eql(u8, cfg.backendName(), "raylib");
                // Preview mouse-input forwarding never runs on a loop backend:
                // the raylib imgui bridge (`bridges/raylib`, rlImGui) does NOT
                // export the `imgui_bridge_mouse_*` externs
                // `PREVIEW_INPUT_DISPATCH` declares — rlImGui reads raylib's own
                // input each frame — so a raylib+imgui build that emitted the
                // imgui dispatch failed to link with
                // `undefined symbol: _imgui_bridge_mouse_button`. This loop
                // lifecycle path is reached by raylib desktop (and other loop
                // backends), so it must always take the STUB; the imgui
                // dispatch lives on the callback site above.
                const input_dispatch: []const u8 = PREVIEW_INPUT_DISPATCH_STUB;
                const module_vars_loop = if (is_raylib_desktop)
                    try std.mem.concat(allocator, u8, &.{ PREVIEW_HELPERS, PREVIEW_READBACK_HELPERS, input_dispatch, scripting_decls })
                else
                    try std.mem.concat(allocator, u8, &.{ PREVIEW_HELPERS, input_dispatch, scripting_decls });
                defer allocator.free(module_vars_loop);
                const preview_setup_loop = if (is_raylib_desktop)
                    try std.mem.concat(allocator, u8, &.{ PREVIEW_LOOP_SETUP, PREVIEW_READBACK_SETUP })
                else
                    PREVIEW_LOOP_SETUP;
                defer if (is_raylib_desktop) allocator.free(preview_setup_loop);
                const readback_block = if (is_raylib_desktop) PREVIEW_READBACK_LOOP else "";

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
                    .module_vars = module_vars_loop,
                    // Preview-mode wiring (labelle-assembler#94). Always
                    // emitted; runtime parse returns null when the flag is
                    // absent so the block is a no-op for non-preview runs.
                    .preview_setup = preview_setup_loop,
                    .preview_heartbeat = PREVIEW_HEARTBEAT_LOOP,
                    .preview_readback = readback_block,
                    // Editor-preview holes — see the callback render above.
                    // No first-party loop backend targets wasm (wasm forces
                    // the callback lifecycle), so these are empty here today;
                    // provided anyway so a template carrying the holes never
                    // leaks a literal `{{editor_*}}` into generated code.
                    .editor_bind = editor_bind,
                    .editor_sim_open = editor_sim_open,
                    .editor_sim_close = editor_sim_close,
                }, bw);
            }
        }
    };
}
