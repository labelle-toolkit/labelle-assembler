//! Top-of-file `@import` blocks + the JSONC scene-loader block emitted
//! into the generated `main.zig`.
//!
//! Extracted from `main_template.zig`'s orchestrator (labelle-assembler
//! file-size refactor) following the `blocks/*.zig` mixin pattern. Each
//! writer consumes the scan slices already borrowed onto `Codegen`
//! (`hook_names`, `event_names`, `enum_names`, `jsonc_scene_names`,
//! `gizmo_names`) and the project `cfg`, then writes its block into the
//! caller's `Allocating` writer — no allocations, no template state,
//! byte-identical to the inline regions it replaces.
//!
//! The JSONC scene writer also calls back into the
//! `SceneManifestsMixin` methods (`writeSceneAssetManifests` /
//! `writeSceneInitialStateManifests`) via `self`, preserving the exact
//! emit order of the original inline block.

const std = @import("std");
const idents = @import("../idents.zig");
const scan = @import("../scan.zig");

const pathToIdent = scan.pathToIdent;
const eventVariantName = idents.eventVariantName;

/// Mixin factory for `Codegen`. Reads `hook_names`, `event_names`,
/// `enum_names`, `jsonc_scene_names`, `prefab_names`, `gizmo_names`,
/// and `cfg` from `self`.
pub fn Mixin(comptime Self: type) type {
    return struct {
        /// Hook imports block.
        ///
        /// The wasm32-emscripten panic-handler override
        /// (labelle-assembler#141) is emitted at the top of this block so
        /// its root declarations land near `const std = @import("std")`
        /// in the generated `main.zig`. They
        /// MUST appear at module root for Zig to honor them, and this
        /// block is rendered right after the stdlib imports in
        /// `labelle-engine/codegen/main.zig.template`.
        pub fn writeHookImportsBlock(self: *Self, w: anytype, ident_buf: *[256]u8) !void {
            const cfg = self.cfg;
            const hook_names = self.hook_names;
            if (cfg.platform == .wasm) {
                try w.writeAll(@import("../preview/wasm_workaround.zig").SLOT);
            }
            if (hook_names.len > 0 or self.hasPackHooks()) {
                try w.writeAll("\n// --- Hook imports ---\n");
                for (hook_names) |name| {
                    const ident = pathToIdent(name, ident_buf);
                    try w.print("const {s} = @import(\"hooks/{s}.zig\");\n", .{ ident, name });
                }
                // Pack hooks (Packs RFC §4, #440): aliased `<pack>__<ident>`
                // so two packs shipping `overlay.zig` don't collide. The alias
                // MUST match the receiver-type + instance idents the hook
                // blocks emit. #498 PR 2: the RHS goes through the pack
                // MODULE's re-export (`.hooks.<ident>` — same `pathToIdent`
                // both sides), never a path import (dual-module error).
                var pack_prefix_buf: [128]u8 = undefined;
                for (self.pack_scans) |pack| {
                    const prefix = scan.packNamespacePrefix(pack.name, &pack_prefix_buf);
                    for (pack.hook_names) |name| {
                        const ident = pathToIdent(name, ident_buf);
                        try w.print("const {s}__{s} = @import(\"pack__{s}\").hooks.{s};\n", .{ prefix, ident, prefix, ident });
                    }
                }
            }
        }

        /// External-backend contract-verification guard (epic #386 Phase 6b)
        /// plus per-sub-surface contract-VERSION asserts (contract versioning,
        /// labelle-assembler#453 item 1).
        ///
        /// Emitted at module root (right after the hook imports) ONLY for an
        /// external `backend_package`. A fetched out-of-tree backend has no
        /// enum-path codegen to vet it, so we assert its modules satisfy
        /// labelle-core's render / window / input contracts up front. A missing
        /// required decl then fails with a decl-naming message from
        /// `core.assert{Backend,Window,Input}` at the very start of the build,
        /// instead of surfacing as a deep error from inside engine wiring.
        ///
        /// On top of the shape check, each sub-surface gets a DIRECTIONAL
        /// version assert: a backend may publish `targets_<surface>_contract`
        /// (a `u32`) declaring which revision of that contract it was built
        /// against. We compare it to labelle-core's `<SURFACE>_CONTRACT_VERSION`
        /// and `@compileError` on ANY mismatch, naming which side to upgrade:
        ///   * backend N  >  core M  -> the backend was built against a newer
        ///     contract than this labelle-core provides -> upgrade labelle-core.
        ///   * backend N  <  core M  -> a breaking contract change landed in
        ///     labelle-core the backend hasn't adopted -> upgrade the backend.
        /// Both checks are wrapped in `@hasDecl(...)`, so a backend that hasn't
        /// adopted `targets_*` yet is completely unaffected -- the guarded body
        /// is not analyzed when the guard is comptime-false. This is the
        /// no-flag-day property: opting in is per-backend, per-surface.
        ///
        /// Built-in backends emit nothing here -- they're vetted by the enum path
        /// (and their own in-module asserts). (Post-#386 every backend resolves
        /// to an external provider package, so this branch always runs; the
        /// `isExternal()` gate is retained as defensive dead code.)
        ///
        /// `backend_gfx` / `backend_window` / `backend_input` / `backend_audio`
        /// and `labelle-core` are all root module deps of the generated
        /// `main.zig`, so the imports resolve without any extra wiring.
        pub fn writeBackendContractCheck(self: *Self, w: anytype) !void {
            if (!self.cfg.isExternal()) return;
            try w.writeAll(
                \\
                \\// --- External backend contract verification (labelle-assembler#386 Phase 6b) ---
                \\// Assert the fetched out-of-tree backend satisfies labelle-core's render /
                \\// window / input contracts, naming any missing decl HERE rather than deep in
                \\// engine wiring. Built-in backends skip this (vetted by the enum path).
                \\comptime {
                \\    const _backend_contract_core = @import("labelle-core");
                \\
                \\    // --- Directional per-sub-surface contract-VERSION asserts (labelle-assembler#453) ---
                \\    // Emitted BEFORE the shape asserts below: a `targets_<surface>_contract`
                \\    // mismatch must report the DIRECTIONAL "upgrade labelle-core / upgrade the
                \\    // backend" message FIRST -- if a shape assert @compileError'd first (a
                \\    // decl the newer contract renamed/added), that directional guidance would
                \\    // never fire. Each surface is checked only when the backend opts in by
                \\    // declaring `targets_<surface>_contract` (@hasDecl guard = no flag day).
                \\    const _bc_gfx = @import("backend_gfx");
                \\    const _bc_window = @import("backend_window");
                \\    const _bc_input = @import("backend_input");
                \\    const _bc_audio = @import("backend_audio");
                \\
            );
            const Surface = struct {
                mod: []const u8,
                decl: []const u8,
                core: []const u8,
                human: []const u8,
            };
            const surfaces = [_]Surface{
                .{ .mod = "_bc_gfx", .decl = "targets_draw_contract", .core = "DRAW_CONTRACT_VERSION", .human = "draw" },
                .{ .mod = "_bc_gfx", .decl = "targets_loader_contract", .core = "LOADER_CONTRACT_VERSION", .human = "loader" },
                .{ .mod = "_bc_window", .decl = "targets_window_contract", .core = "WINDOW_CONTRACT_VERSION", .human = "window" },
                .{ .mod = "_bc_input", .decl = "targets_input_contract", .core = "INPUT_CONTRACT_VERSION", .human = "input" },
                .{ .mod = "_bc_audio", .decl = "targets_audio_playback_contract", .core = "AUDIO_PLAYBACK_CONTRACT_VERSION", .human = "audio-playback" },
                .{ .mod = "_bc_audio", .decl = "targets_audio_loader_contract", .core = "AUDIO_LOADER_CONTRACT_VERSION", .human = "audio-loader" },
            };
            for (surfaces) |s| {
                try w.print(
                    \\    if (@hasDecl({[mod]s}, "{[decl]s}")) {{
                    \\        if ({[mod]s}.{[decl]s} > _backend_contract_core.{[core]s})
                    \\            @compileError(std.fmt.comptimePrint("backend targets {[human]s}-contract v{{d}} but this labelle-core provides v{{d}} -- upgrade labelle-core", .{{ {[mod]s}.{[decl]s}, _backend_contract_core.{[core]s} }}));
                    \\        if ({[mod]s}.{[decl]s} < _backend_contract_core.{[core]s})
                    \\            @compileError(std.fmt.comptimePrint("backend targets {[human]s}-contract v{{d}} but this labelle-core expects v{{d}} -- a breaking {[human]s}-contract change landed; upgrade the backend", .{{ {[mod]s}.{[decl]s}, _backend_contract_core.{[core]s} }}));
                    \\    }}
                    \\
                , .{ .mod = s.mod, .decl = s.decl, .core = s.core, .human = s.human });
            }
            try w.writeAll(
                \\
                \\    // Shape asserts run AFTER the version asserts above (see note there):
                \\    // the backend must satisfy labelle-core's render / window / input contract
                \\    // SURFACE (every required decl present) once its version is known-compatible.
                \\    _backend_contract_core.assertBackend(@import("backend_gfx"));
                \\    _backend_contract_core.assertWindow(@import("backend_window"));
                \\    _backend_contract_core.assertInput(@import("backend_input"));
                \\}
                \\
            );
        }

        /// Target-default persistent storage (labelle-assembler#998, epic
        /// labelle-bgfx#301).
        ///
        /// Emits `pub const DefaultStorage` at the root of `main.zig`, so game
        /// code reaches it as `@import("root").DefaultStorage`. It is
        /// `engine.storage.DefaultWith(...)` (engine#977): native files, or
        /// IndexedDB on the browser. Browser bindings come from the
        /// project-selected platform provider, never from the renderer:
        ///
        /// - **wasm with a provider module:** `@import("platform_provider")` is
        ///   passed as `.web_bindings` when it exposes the binding ABI
        ///   (`begin`, `status`, `length`, `copy`, `release`;
        ///   docs/persistent-blobs.md in labelle-engine). A provider without
        ///   them leaves storage to the legacy lookup.
        /// - **Every other case:** `.web_bindings = null` and no
        ///   `platform_provider` import, so native builds see nothing web-only.
        ///
        /// `.backend = BackendGfx` keeps the legacy lookup for renderers that
        /// still ship `PersistentStorage` (labelle-bgfx before #304). The
        /// engine prefers the provider when both exist. An explicit
        /// `options.store` still wins, and the instance owns the store's
        /// lifetime, as `DefaultWith` defines. Engines without `DefaultWith`
        /// fall back to `storage.Default(BackendGfx)`; engines without
        /// `storage` get an empty struct.
        ///
        /// The provider's C bridge is not emitted here: the provider's
        /// `platform.hook.zig` `wire` adds it once (labelle-web skips it when a
        /// legacy renderer already compiles its own copy).
        pub fn writeStorageBlock(self: *Self, w: anytype) !void {
            const provider_bindings = self.cfg.platform == .wasm and self.platform_provider_module;
            try w.writeAll(
                \\
                \\// --- Persistent storage (labelle-assembler#998) ---
                \\// Game code: `@import("root").DefaultStorage.init(allocator, .{ .app_id = ... })`.
                \\// Browser bindings come from the project's platform provider, not the renderer.
                \\
            );
            if (provider_bindings) {
                try w.writeAll(
                    \\const labelle_storage_web_bindings: ?type = blk: {
                    \\    const provider = @import("platform_provider");
                    \\    for ([_][]const u8{ "begin", "status", "length", "copy", "release" }) |decl| {
                    \\        if (!@hasDecl(provider, decl)) break :blk null;
                    \\    }
                    \\    break :blk provider;
                    \\};
                    \\
                );
            } else {
                try w.writeAll("const labelle_storage_web_bindings: ?type = null;\n");
            }
            try w.writeAll(
                \\pub const DefaultStorage = if (!@hasDecl(engine, "storage"))
                \\    struct {}
                \\else if (@hasDecl(engine.storage, "DefaultWith"))
                \\    engine.storage.DefaultWith(.{ .web_bindings = labelle_storage_web_bindings, .backend = BackendGfx })
                \\else
                \\    engine.storage.Default(BackendGfx);
                \\
            );
        }

        /// Event imports block.
        ///
        /// Use the file basename (no path escape) as the import alias so
        /// the alias matches the union variant name below, which in turn
        /// matches the user's handler function name. Plugin events use
        /// `pathToIdent` because plugin-namespaced names
        /// (`<plugin>__<event>`) need escapes for path safety; in-tree
        /// game events do not — the basename is already a valid Zig
        /// identifier (the user's handler references it).
        pub fn writeEventImportsBlock(self: *Self, w: anytype) !void {
            const event_names = self.event_names;
            if (event_names.len > 0 or self.hasPackEvents()) {
                try w.writeAll("\n// --- Event imports ---\n");
                for (event_names) |name| {
                    const ident = eventVariantName(name);
                    try w.print("const {s} = @import(\"events/{s}.zig\");\n", .{ ident, name });
                }
                // Pack events (Packs RFC §4, #439). Same alias = variant-name
                // convention as game events, under the invisible `<pack>__`
                // prefix (#440) so two packs shipping `hit.zig` don't collide
                // on the import alias. The alias here MUST match the variant
                // type reference in `writePackEventVariants`. #498 PR 2: the
                // RHS goes through the pack MODULE's re-export — the accessor
                // is `pathToIdent(stem)` (what `renderPackRoot` declares); the
                // ALIAS keeps the `eventVariantName` convention.
                var pack_prefix_buf: [128]u8 = undefined;
                var stem_ident_buf: [256]u8 = undefined;
                for (self.pack_scans) |pack| {
                    const prefix = scan.packNamespacePrefix(pack.name, &pack_prefix_buf);
                    for (pack.event_names) |name| {
                        const ident = eventVariantName(name);
                        const stem_ident = pathToIdent(name, &stem_ident_buf);
                        try w.print("const {s}__{s} = @import(\"pack__{s}\").events.{s};\n", .{ prefix, ident, prefix, stem_ident });
                    }
                }
            }
        }

        /// Enum imports block.
        pub fn writeEnumImportsBlock(self: *Self, w: anytype, ident_buf: *[256]u8) !void {
            const enum_names = self.enum_names;
            if (enum_names.len > 0) {
                try w.writeAll("\n// --- Enum imports ---\n");
                for (enum_names) |name| {
                    const ident = pathToIdent(name, ident_buf);
                    try w.print("const {s} = @import(\"enums/{s}.zig\");\n", .{ ident, name });
                }
            }
        }

        /// JSONC scene block — embedded scene loaders + scene asset /
        /// initial-state manifests.
        pub fn writeJsoncSceneBlock(self: *Self, w: anytype, ident_buf: *[256]u8) !void {
            const jsonc_scene_names = self.jsonc_scene_names;
            const prefab_names = self.prefab_names;
            const gizmo_names = self.gizmo_names;
            // A pack that ships prefabs (Packs RFC §4, #439) needs `JsoncBridge`
            // declared even when the game root has no scenes/prefabs — the
            // embedded-prefab registration in the lifecycle block calls it.
            if (jsonc_scene_names.len > 0 or prefab_names.len > 0 or self.hasPackPrefabs()) {
                try w.writeAll("\n// --- JSONC scene loaders (embedded) ---\n");
                if (gizmo_names.len > 0) {
                    try w.writeAll("const JsoncBridge = engine.JsoncSceneBridgeWithGizmos(AssembledGame, Components, Gizmos);\n");
                } else {
                    try w.writeAll("const JsoncBridge = engine.JsoncSceneBridge(AssembledGame, Components);\n");
                }
                for (jsonc_scene_names) |name| {
                    const ident = pathToIdent(name, ident_buf);
                    try w.print(
                        \\const jsonc_{s}_loader = struct {{
                        \\    const embedded_source = @embedFile("scenes/{s}.jsonc");
                        \\    fn load(game: *AssembledGame) anyerror!void {{
                        \\        return JsoncBridge.loadSceneFromSource(game, embedded_source, "prefabs");
                        \\    }}
                        \\}}.load;
                        \\
                    , .{ ident, name });
                }

                // ── Scene → assets map (Asset Streaming RFC, ticket #46) ────
                // Emit a comptime-visible struct that maps each scene's
                // assembler name to the `assets:` array declared at the top of
                // its .jsonc file. Empty arrays are emitted explicitly so the
                // labelle-engine consumer (issue #445) can iterate `entries`
                // without checking for missing keys. See also the upcoming
                // labelle-engine SceneEntry.assets field — this block is the
                // codegen contract that ticket reads.
                try self.writeSceneAssetManifests(w, ident_buf);

                // Same pattern for scene-declared `initial_state`
                // (labelle-engine#500) — emit only the scenes that opted in,
                // so the generated inline-for is a no-op for back-compat.
                try self.writeSceneInitialStateManifests(w);

                if (self.emitsRequestedSceneHook()) try writeRequestedSceneHook(w, jsonc_scene_names);
            }
        }
    };
}

/// `labelle run --scene=<name>` (assembler#751). The CLI passes the name at
/// runtime as `LABELLE_SCENE` → `engine.requestedScene()` and the startup still
/// boots the initial prefab, so this helper — called once per frame from the
/// tick code, before the pause gate — switches afterwards.
///
/// It retries `setScene(requested)` every frame until the current scene IS the
/// requested one: `setScene` defers while the scene's assets are still
/// streaming and never retries on its own (cli#243), which is exactly the
/// frame-0 race booting the scene directly would hit (cli#229). Settles for
/// good once the switch lands, when nothing was requested, when the request is
/// the scene already running, or with ONE warning naming the valid scenes when
/// the name is not a registered scene. Gated on `@hasDecl` so an engine without
/// `requestedScene` keeps building.
fn writeRequestedSceneHook(w: anytype, jsonc_scene_names: []const []const u8) !void {
    try w.writeAll(
        \\
        \\// --- `labelle run --scene=<name>` (labelle-assembler#751) ---
        \\// The CLI passes the scene at runtime (`LABELLE_SCENE`); the startup boots
        \\// the initial prefab, and this switches once the scene's assets allow it.
        \\// Opt out with `.scene_override = .project` when the project's own loading
        \\// controller reads `engine.requestedScene()`.
        \\var requested_scene_settled: bool = false;
        \\const requested_scene_known = "
    );
    for (jsonc_scene_names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(name);
    }
    try w.writeAll(
        \\";
        \\fn honourRequestedScene(game: *AssembledGame) void {
        \\    if (requested_scene_settled) return;
        \\    if (comptime @hasDecl(engine, "requestedScene")) {
        \\        const requested = engine.requestedScene() orelse {
        \\            requested_scene_settled = true;
        \\            return;
        \\        };
        \\        if (game.scenes.get(requested) == null) {
        \\            requested_scene_settled = true;
        \\            game.log.warn("--scene={s}: no such scene; valid scenes: {s}", .{ requested, requested_scene_known });
        \\            return;
        \\        }
        \\        if (game.getCurrentSceneName()) |current| {
        \\            if (std.mem.eql(u8, current, requested)) {
        \\                requested_scene_settled = true;
        \\                return;
        \\            }
        \\        }
        \\        game.setScene(requested) catch |err| {
        \\            requested_scene_settled = true;
        \\            game.log.err("--scene={s}: setScene failed: {s}", .{ requested, @errorName(err) });
        \\        };
        \\    } else {
        \\        requested_scene_settled = true;
        \\    }
        \\}
        \\
    );
}
