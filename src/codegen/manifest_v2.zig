//! Build-graph manifest **v2** type foundation + header-first version parse
//! (epic #453 item 3, PR 1 — see `docs/design/manifest-v2-build-graph.md`).
//!
//! This module is the TYPE + PARSE half of manifest-v2. It is fully ADDITIVE:
//! nothing here is wired into `build_files.zig` / codegen yet (that is PR 2/3).
//! The v1 splice (`manifest_splice.zig`) is untouched and remains the live
//! codegen route; a v1 (or field-less) manifest routes to it exactly as today.
//!
//! ## Why a header-first parse (the critical correction, design §3/§6)
//!
//! A v2 struct that makes `manifest_version` *mandatory* cannot be used to
//! route v1 manifests: a legacy `backend.manifest.zon` has
//! NO `manifest_version` field, and `.ignore_unknown_fields = true` only skips
//! *extra* fields — it does not supply a *missing required* one. A direct
//! `fromSliceAlloc(BackendManifestV2, …)` on a v1 manifest therefore fails to
//! parse *before* any `>= 2` gate can run. So we parse a tiny
//! `ManifestHeader { manifest_version: u8 = 1 }` FIRST (defaulted, so an absent
//! field reads as 1), then dispatch on a bounded range — mirroring
//! `plugin_manifest.zig`'s `< 1 or > SUPPORTED_MANIFEST_VERSION` discipline.

const std = @import("std");
const zon_owned = @import("../zon_owned.zig");
const removed_targets = @import("../removed_targets.zig");
const config = @import("../config.zig");
const backend_registry = @import("../backend_registry.zig");

const ProjectConfig = config.ProjectConfig;

/// Highest `manifest_version` this assembler release understands. v2 is the
/// build-graph schema below; v1 (or a field-less manifest) routes to the
/// existing splice + enum path. Bump when a new schema version lands that
/// older assemblers cannot safely treat as `ignore_unknown_fields`.
///
/// Mirrors `plugin_manifest.zig`'s `SUPPORTED_MANIFEST_VERSION` gate.
pub const SUPPORTED_MANIFEST_VERSION: u8 = 2;

/// Canonical filename of the build-graph manifest **v2** (epic #453 item 3). A
/// backend opts into the v2 codegen path by SHIPPING this file next to (or
/// instead of) the legacy v1 `backend.manifest.zon`. `generate` auto-detects it
/// by probing the resolved backend package for this name (the production cutover,
/// #472 P2) and threads it through as `backend_manifest_name`. Kept here — beside
/// `SUPPORTED_MANIFEST_VERSION` and the parse/dispatch — so the probe, the codegen
/// gate, and the fixtures agree on ONE spelling.
pub const V2_MANIFEST_NAME = "backend.manifest.v2.zon";

/// Parsed FIRST, before the full schema (design §3). Defaulted so a v1 manifest
/// (no `manifest_version` field) reads as version 1 instead of failing to parse,
/// and `ignore_unknown_fields` makes it tolerate every OTHER field the real
/// manifest carries (v1 splice fields or the full v2 surface). This reads only
/// the version off ANY manifest shape.
pub const ManifestHeader = struct {
    manifest_version: u8 = 1,
};

/// v2 build-graph manifest. Parsed from `backends/<dir>/backend.manifest.zon`
/// only after `ManifestHeader.manifest_version >= 2`. Every field is DATA the
/// assembler wires generically — no backend enum tag appears, and no field is
/// raw Zig source (that was the v1 fragment mistake).
///
/// See design §3 for the full field-by-field rationale.
pub const BackendManifestV2 = struct {
    /// Present + defaulted so the same struct round-trips through the header
    /// pre-pass. The full struct is only ever parsed when the header already
    /// proved this is `>= 2`.
    manifest_version: u8 = 1,

    /// Package identity — carried forward from v1 `dir_name`/`dep_name`.
    dir_name: []const u8,
    dep_name: []const u8,
    /// Canonical namespaced ID checked for collisions (RFC "Provider identity").
    /// e.g. "labelle.bgfx". Optional for back-compat (derived for built-ins).
    id: ?[]const u8 = null,

    /// Capabilities this provider advertises — CARRIED FORWARD FROM v1, not
    /// dropped. Feeds `capabilities.validate` (the resolve-time negotiation
    /// seam). Dropping it from v2 would let a backend opt into v2 and thereby
    /// bypass the check third-party providers are gated on. Same nominal type
    /// and back-compat rule as v1: a manifest WITHOUT the field (null) only
    /// warns; any declared set, an explicit empty `.{}` included, opts into
    /// enforcement.
    capabilities: ?[]const config.Capability = null,

    /// Curated post-fx passes this backend implements (labelle-gfx#305 P2/P3) —
    /// the DATA mirror of `core.postFxCapabilities(...)`, carried on the v2
    /// manifest exactly like the v1 `ProviderManifest` slice so the resolve-time
    /// check reads it off whichever manifest shape the backend ships. OPTIONAL so
    /// a v2 manifest predating the field parses as `null` (skip the check — can't
    /// know); an explicit empty `.{}` means the backend implements NONE (the
    /// whole post-fx stack is inert). Feeds `capabilities.warnUnsupportedPostFx`.
    post_fx_passes: ?[]const config.PostFxKind = null,

    /// Named modules the provider exposes. Replaces the four hand-written
    /// `.module("gfx"/"input"/"audio"/"window")` lines in every fragment.
    /// Platform-scoped modules (bgfx-Android's `android_app`) are declared under
    /// `.platforms.<p>.extra_modules`.
    modules: []const ModuleDecl,

    /// BASE `b.dependency` options — the set applied to EVERY platform. Names
    /// are declared here so they are comptime-known in generated source; values
    /// come from a closed predicate set (`DepOption.ValueSource`). Per-platform
    /// `PlatformEntry.dep_options` override-by-name and append to this base.
    /// Only options common to ALL supported platforms belong here — an option
    /// some platform must NOT pass is a per-platform append, never a base entry
    /// (there is no subtractive form).
    dep_options: []const DepOption = &.{},

    /// OPTIONAL (labelle-assembler#996). Build options this backend's own
    /// `build.zig` takes from the project's platform provider. When a provider
    /// is selected for the generate target, each name is forwarded into the
    /// backend `b.dependency` literal as
    /// `.<name> = platformOption(platform_configured.dep_options, "<name>")`:
    /// the value the provider's `configure` returned, or null (option unset)
    /// when this target's provider does not return it. The list is shared by
    /// every target, and each target has its own provider. The assembler
    /// knows none of these names. Empty (every released backend) = nothing
    /// forwarded.
    platform_options: []const []const u8 = &.{},

    /// Per-platform, per-OS system libraries → `linkSystemLibrary`.
    system_libs: SystemLibs = .{},

    /// Per-platform Apple frameworks → `linkFramework` (Zig distinguishes these
    /// from system libs).
    frameworks: Frameworks = .{},

    /// The (backend × platform) matrix. Absent platform = unsupported.
    platforms: Platforms,

    /// OPTIONAL. Relative path to the provider's build hook (design §4). Absent
    /// = fully declarative backend, no hook compiled/called.
    ///
    /// This MUST point at a DEDICATED hook file (convention `backend.hook.zig`),
    /// NOT the provider's own `build.zig` — the latter carries top-level imports
    /// (e.g. `@import("zbgfx")`) resolvable only in the provider's build context,
    /// absent from the generated ROOT package the assembler imports the hook
    /// into. The dedicated hook file makes no package-local import assumptions;
    /// anything it needs from the provider package it takes through
    /// `HookContext.backend_dep`.
    build_hook: ?[]const u8 = null,

    /// OPTIONAL (labelle-assembler#1052). The versions THIS release of the
    /// backend needs of the packages it is built with. When present it
    /// replaces the assembler's own per-backend floor tables
    /// (`version_floors.zig`) for this package, whoever publishes it. Null
    /// (every release before the field) keeps the tables. Older assemblers
    /// skip the field.
    requires: ?Requires = null,

    /// OPTIONAL (labelle-assembler#1052). This backend builds games that own
    /// `.sc` materials: its `gfx` module speaks core's material contract v2,
    /// and its runtime reads the containers the assembler's material shaderc
    /// writes (`docs/shader-materials.md`). A field, not a `Capability`: the
    /// capability list is a strict enum, so an older assembler would reject
    /// the whole manifest over a tag it does not know.
    game_materials: bool = false,

    pub const Requires = struct {
        /// labelle-core below this does not COMPILE with the backend: refused.
        core: ?Floor = null,
        /// The labelle-core it is released against. Below it the project
        /// builds, but something is missing: warned.
        core_recommended: ?Floor = null,
        /// Judged only for a project that builds for Android.
        android: Android = .{},

        pub const Android = struct {
            /// The `android` platform provider plugin (labelle-android).
            provider: ?Floor = null,
            /// The project's `.assembler_version`.
            assembler: ?Floor = null,
        };

        pub const Floor = struct {
            /// `MAJOR.MINOR.PATCH`.
            at_least: []const u8,
            /// The reason, as the diagnostic prints it. Optional, but
            /// without it the user only learns the number.
            why: []const u8 = "",
        };

        /// The first `.at_least` that is not a plain MAJOR.MINOR.PATCH, or
        /// null. `isTagVersion` too: `std.SemanticVersion` alone takes a
        /// numeric core like `1_0.2.3`.
        fn badVersion(self: Requires) ?[]const u8 {
            for ([_]?Floor{ self.core, self.core_recommended, self.android.provider, self.android.assembler }) |opt| {
                const f = opt orelse continue;
                const v = std.SemanticVersion.parse(f.at_least) catch return f.at_least;
                if (v.pre != null or v.build != null or !config.isTagVersion(f.at_least)) return f.at_least;
            }
            return null;
        }
    };

    pub const ModuleDecl = struct {
        /// Provider module name, e.g. "gfx".
        name: []const u8,
        /// Root import alias — the KEY the generated root imports this module
        /// under. Current templates import provider modules as
        /// `backend_gfx`/`backend_input`/… and lifecycle code does
        /// `@import("backend_gfx")`, so the alias MUST be preserved or v2 stops
        /// compiling at every `@import("backend_*")`. Defaults to
        /// `backend_<name>` so the common case needs no restatement (the default
        /// itself is applied by the wiring, PR 2+; here it is manifest data).
        root_alias: ?[]const u8 = null,
        /// Informational for `b.dependency`-sourced modules.
        source: []const u8,
    };

    pub const ArtifactDecl = struct {
        /// `b.dependency(...).artifact(name)`.
        name: []const u8,
        /// Force `-fPIC` (Android `.so` requirement, #147).
        pic: bool = false,
    };

    /// A `b.dependency` option. `name` is declarative (rendered into source, so
    /// comptime-known when build.zig compiles); `value` names ONE of a closed,
    /// assembler-known predicate set — never arbitrary runtime data (design §4).
    /// There is deliberately NO `DependencyOptions` type and NO `pre_wire` hook:
    /// a `b.dependency` options literal needs comptime-known field names, so a
    /// runtime `[]Flag` return cannot expand into it.
    pub const DepOption = struct {
        /// e.g. "with_imgui", "dont_link_system_libs".
        name: []const u8,
        value: ValueSource,

        /// The closed predicate set the assembler knows how to compute — the
        /// exact `paramValue` predicates the v1 splice uses today
        /// (`manifest_splice.zig`), plus the literal-true/false the mobile
        /// `dont_link_system_libs` flag needs. Extending it is a deliberate
        /// schema + assembler change (the VALUE logic is trusted assembler
        /// code; the NAME is free manifest data).
        pub const ValueSource = enum {
            /// `cfg.resolved_gui.name == "imgui"` (with_imgui / gui_enabled).
            gui_is_imgui,
            /// literal `true` (e.g. `dont_link_system_libs = true` on mobile).
            true_literal,
            /// literal `false`.
            false_literal,
        };
    };

    /// Per-OS lists so the `switch (target.result.os.tag)` blocks in
    /// `.link_wgpu` become data.
    pub const OsLibs = struct {
        macos: []const []const u8 = &.{},
        linux: []const []const u8 = &.{},
        windows: []const []const u8 = &.{},
    };

    pub const SystemLibs = struct {
        desktop: OsLibs = .{},
        android: []const []const u8 = &.{},
        /// usually empty — emcc handles these.
        wasm: []const []const u8 = &.{},
    };

    pub const Frameworks = struct {
        /// OpenGL(macos)/Metal etc.
        desktop: OsLibs = .{},
    };

    pub const Target = union(enum) {
        /// desktop: `b.standardTargetOptions`.
        native,
        /// fixed cross target (wasm32-emscripten).
        triple: []const u8,
        /// computed by the `resolve_target` phase (design §4): Android.
        resolved,
    };

    pub const Package = union(enum) {
        binary,
        /// Android. Generates NO packaging step (labelle-cli#405): the
        /// labelle-android provider packages the APK. `.manifest` is still
        /// ACCEPTED — released labelle-bgfx manifests carry
        /// it, and rejecting it would break every pinned backend — but it is
        /// never read. It defaults to "" so a backend can drop it
        /// (`.package = .{ .apk = .{} }`).
        apk: struct { manifest: []const u8 = "" },
        web: struct { shell: ?[]const u8 = null },
    };

    pub const RootBuildDep = struct {
        /// `build.zig.zon` key, e.g. "emsdk".
        name: []const u8,

        /// How the emitted `build.zig.zon` entry resolves. REQUIRED — a bare key
        /// name is not enough: `b.dependency(name, .{})` cannot invent a
        /// url+hash from an arbitrary name.
        resolution: Resolution,

        /// Declare the dependency `.lazy = true` in the generated
        /// `build.zig.zon` (labelle-assembler#823), so Zig fetches it only when
        /// a build script asks for it with `b.lazyDependency`. A backend sets it
        /// when its hook resolves the dep that way and only when needed, e.g.
        /// bgfx's wasm `post_wire` never needs the emsdk package when a valid
        /// `EMSDK` is set. The hook must then never call `b.dependency(name)`:
        /// Zig panics on that for a lazy entry. Honoured for `.builtin` and
        /// `.remote`; a `.path` dependency is never fetched, so it is ignored
        /// there. Default false: the entry stays eager, exactly as before, and
        /// assemblers older than #823 ignore the field (unknown fields are
        /// skipped), so a manifest can set it without raising its floor.
        lazy: bool = false,

        pub const Resolution = union(enum) {
            /// url+hash, emitted verbatim into build.zig.zon (as `dep_emsdk` does).
            remote: struct { url: []const u8, hash: []const u8 },
            /// relative/absolute path dependency.
            path: []const u8,
            /// A resolution the assembler already knows how to emit (emsdk is the
            /// only one today).
            builtin,
        };
    };

    pub const PlatformEntry = struct {
        /// Entry-point / main-loop template, replacing v1 `main_loop_template`.
        entry: []const u8,

        /// Run-loop style — MUST be per-platform, not top-level: bgfx-desktop is
        /// `.loop` while bgfx-Android is `.callback` (NativeActivity). `.callback`
        /// = windowing runtime owns the loop; `.loop` = generated main drives
        /// `while (!quit)`.
        loop_style: LoopStyle,

        /// How the cross-compile target is chosen. `.native` for desktop; a fixed
        /// `.triple` for wasm; and `.resolved` for Android, computed
        /// dynamically by the `resolve_target` phase (design §4).
        target: Target,

        /// Root-module PIC (Android `.so`). Static per-platform fact.
        pic: bool = false,

        /// `root_module.link_libc = true`. Captured per-platform because mobile
        /// specs set it and desktop does not.
        link_libc: bool = false,

        /// Artifacts scoped to THIS platform — presence differs by platform
        /// (bgfx-desktop links `bgfx`+`glfw`; bgfx-Android only `bgfx`).
        artifacts: []const ArtifactDecl = &.{},

        /// Per-platform `b.dependency` option additions/overrides, merged over
        /// the base `dep_options` to form the FINAL option set for THIS platform.
        /// The merge is a COMPTIME set operation keyed by `name` (override on
        /// collision, append otherwise), with NO subtractive form (design §3/§4).
        dep_options: []const DepOption = &.{},

        /// Extra platform-only modules (bgfx-Android `android_app`). These MUST
        /// set an explicit `root_alias` when the generated root imports them
        /// under a name that is not `backend_<module_name>` (bgfx-Android's
        /// `android_app` is published as `backend_app`).
        extra_modules: []const ModuleDecl = &.{},

        /// Root `build.zig.zon` build-time dependencies the hook resolves via
        /// `b.dependency` at consumer build time (e.g. wasm hooks call
        /// `b.dependency("emsdk", .{})`). Each entry carries its own resolution.
        root_build_deps: []const RootBuildDep = &.{},

        /// Packaging recipe handed to the shared platform-packager.
        package: Package,

        /// Which callback-lifecycle blocks this entry template's holes consume
        /// (assembler#501). Names a CLOSED, assembler-known block library —
        /// never raw Zig source (the v1 fragment mistake, see the
        /// `BackendManifestV2` doc). `null` on a `.callback` entry means
        /// "undeclared": codegen still REJECTS a non-enum-tag callback backend
        /// (the fail-fast safety property at `lifecycle/render.zig`). Only a
        /// declaration lifts that rejection. Irrelevant on a `.loop` entry (the
        /// loop path emits no callback blocks). Additive + defaulted so every
        /// existing v2 manifest keeps parsing unchanged.
        lifecycle: ?Lifecycle = null,

        /// Socket-preview frame readback this entry's backend provides
        /// (assembler#943). Read on a `.loop` entry: `.window_preview_pbo`
        /// says the backend's `window` module exposes `preview_pbo`
        /// (`attach(vtable, allocator)` / `frame()` / `deinit()`, the vtable
        /// fields of the `PreviewPboVtable` the bridges fill), so codegen wires
        /// `LABELLE_PREVIEW` frames through it and fills the entry template's
        /// `{{preview_readback}}` hole. `.none` (the default) keeps the
        /// control plane only (hello / heartbeat / bye, no pixels).
        /// Additive + defaulted, so every existing v2 manifest parses unchanged.
        preview_readback: PreviewReadback = .none,

        pub const LoopStyle = enum { callback, loop };

        /// The declarable loop-path preview readback (assembler#943). A
        /// closed set: each value names a block whose Zig source lives in the
        /// assembler (`preview/loop.zig`), never in the manifest.
        pub const PreviewReadback = enum { none, window_preview_pbo };

        /// The declarable callback-lifecycle block set (assembler#501, extended
        /// #461). Flags/enums only — each names a fixed block whose BODY lives in
        /// the assembler (`lifecycle/render.zig`), not the manifest. Selecting a
        /// block is data; its Zig source is assembler-owned.
        ///
        /// One control is PRIVILEGED — `android_register = .bgfx_shell` emits a
        /// block that references backend-private symbols (the bgfx
        /// NativeActivity-shell register). A backend outside the reserved
        /// `labelle.*` namespace that declares it is rejected at manifest
        /// validation (`assertLifecyclePrivilege`), preserving the third-party
        /// foot-gun protection from the original #501 design while letting the
        /// built-in bgfx backend express its shape as DATA instead of a
        /// `cfg.backend` enum branch (#461). An unprivileged callback backend
        /// still gets `PREVIEW_HELPERS` + the input-dispatch stub in
        /// `module_vars`, empty preview holes, and no Android registers (the
        /// enum-, imgui-, shell-free defaults below).
        pub const Lifecycle = struct {
            /// Emit `var runner: Runner = undefined;` at module scope (the
            /// callback `init_code` assigns it; the per-frame `tick_code` reads
            /// it — so it can't be an init-scope local).
            runner_module_var: bool = true,
            /// Emit the `{{cleanup_code}}` callback body (runner/plugin/GUI
            /// teardown) — callback backends have no `defer` scope to hang it on.
            cleanup_callback: bool = false,
            /// Use the imgui-conditional input-dispatch variant in
            /// `{{module_vars}}` (bgfx-android) rather than the safe
            /// no-op stub (wasm / unprivileged third-party). #461.
            imgui_dispatch: bool = false,
            /// Which preview block set the lifecycle wires. #461.
            preview: Preview = .none,
            /// Which Android registration seam the lifecycle wires. `bgfx_shell`
            /// is PRIVILEGED (`labelle.*` only). #461.
            android_register: AndroidRegister = .none,

            /// Preview-readback wiring, mirrors `lifecycle/render.zig`'s
            /// `CallbackPreview`. `callback_basic` is the generic emscripten
            /// INIT/HEARTBEAT pair (any first-party wasm callback).
            pub const Preview = enum { none, callback_basic };
            /// Android registration seam, mirrors `lifecycle/render.zig`'s
            /// `AndroidRegister`. `bgfx_shell` is privileged.
            pub const AndroidRegister = enum { none, bgfx_shell };
        };
    };

    pub const Platforms = struct {
        desktop: ?PlatformEntry = null,
        android: ?PlatformEntry = null,
        wasm: ?PlatformEntry = null,
    };

    /// True if ANY platform's `.lifecycle` selects a PRIVILEGED block — the bgfx
    /// NativeActivity-shell register (`android_register = .bgfx_shell`). It
    /// emits backend-private Zig, so only a reserved `labelle.*` provider may
    /// declare them (`backend_registry.assertLifecyclePrivilege`, #461).
    pub fn declaresPrivilegedLifecycle(self: BackendManifestV2) bool {
        for ([_]?PlatformEntry{
            self.platforms.desktop,
            self.platforms.android,
            self.platforms.wasm,
        }) |maybe_p| {
            const p = maybe_p orelse continue;
            const lc = p.lifecycle orelse continue;
            if (lc.android_register == .bgfx_shell) return true;
        }
        return false;
    }
};

// ── Build hook ABI (types only — NOT invoked here) ───────────────────────

/// Versioned with the hook ABI, independent of `SUPPORTED_MANIFEST_VERSION`.
/// The assembler asserts compatibility before calling a hook (same discipline
/// as `plugin_manifest.zig`'s version gate). Bumps only on a breaking
/// `HookContext`/ABI change.
pub const HOOK_ABI_VERSION: u8 = 2;

/// `post_wire` context (design §4). Every field is valid because `post_wire`
/// runs strictly AFTER `b.dependency` and after the root exe/lib is created.
/// TYPES ONLY in this PR — no hook is imported or invoked.
pub const HookContext = struct {
    /// Asserted `== HOOK_ABI_VERSION` before the hook is called.
    manifest_version: u8,
    /// Resolved (non-optional here).
    backend_dep: *std.Build.Dependency,
    root_module: *std.Build.Module,
    /// For linkLibrary/setLibCFile/addLibraryPath.
    root_artifact: *std.Build.Step.Compile,
    /// From `resolve_target` for Android.
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    platform: config.Platform,

    /// Reserved; no backend implements ios. The ios target was removed
    /// (labelle-assembler#951), and the generated `post_wire` calls always
    /// pass `null`. Kept because bgfx and wgpu declare the field without a
    /// default, so dropping it is a lockstep hook-ABI change for the next
    /// `HOOK_ABI_VERSION` bump.
    ios_sdk_path: ?[]const u8,

    /// Android target SDK version — the libc.txt / addLibraryPath paths embed
    /// `usr/lib/<triple>/<target_sdk_version>`. REQUIRED for Android: the
    /// assembler MUST populate it (from `cfg.android.target_sdk_version`, which
    /// always defaults to a concrete 34) before calling `post_wire` on an
    /// Android build. It is `?u32` only because `HookContext` is shared with the
    /// non-Android platforms (where it is meaningfully null); the Android arm
    /// must PANIC on null rather than paper over it with a silent default (a
    /// `orelse 34` would emit a wrong `usr/lib/<triple>/34` path while appearing
    /// to honor the user's `target_sdk_version`).
    android_target_sdk: ?u32,

    /// Threaded web build (labelle-web#24, wasm only): the hook's emcc arm
    /// links Emscripten pthreads. DEFAULTED: emitted
    /// only on a threaded generation, so normal builds stay byte-identical
    /// and keep compiling against hooks that predate the field.
    wasm_threads: bool = false,
};

// ── Header-first bounded version parse (design §3/§6) ─────────────────────

// Errors the header-first parse can surface:
//   error.BackendManifestParseError    — ZON parser rejected the file
//   error.BackendManifestUnknownVersion — manifest_version is < 2 or
//                                          > SUPPORTED_MANIFEST_VERSION
//
// The v1/legacy build-graph manifest is no longer a codegen input (#461 removed
// the v1 splice + enum path), so `manifest_version < 2` — including a field-less
// legacy `backend.manifest.zon` that reads as version 1 — is REJECTED here.
// Resolve-time identity/capabilities are read separately by
// `manifest_splice.loadProviderManifest`, which does not go through this parse.

/// The lowest `manifest_version` this assembler will still drive codegen from.
/// v1 was retired with the enum/v1 splice (#461); the build-graph manifest is
/// v2-only now.
pub const MINIMUM_MANIFEST_VERSION: u8 = 2;

/// Parse ONLY the version header off any manifest shape (v1 or v2). Defaulted +
/// `ignore_unknown_fields`, so an absent `manifest_version` reads as 1 and every
/// other field is skipped. The header carries no heap allocations, but callers
/// that want symmetry may `zon_owned.free` the result (a no-op).
pub fn parseHeader(allocator: std.mem.Allocator, raw_z: [:0]const u8) !ManifestHeader {
    return zon_owned.fromSliceAlloc(ManifestHeader, allocator, raw_z, null, .{
        .ignore_unknown_fields = true,
    }) catch return error.BackendManifestParseError;
}

/// Header-first bounded parse (design §6 step 1, #461 v2-only):
///   1. Parse `ManifestHeader` to read `manifest_version` (absent ⇒ 1).
///   2. Reject `< MINIMUM_MANIFEST_VERSION` (v1/legacy — no longer supported) or
///      `> SUPPORTED_MANIFEST_VERSION` (a future schema an older assembler must
///      not silently accept) with a readable error.
///   3. Otherwise re-parse into `BackendManifestV2`.
///
/// The re-parse uses `ignore_unknown_fields = true`, matching the repo-wide
/// forward-compat convention (additive fields tolerated within a major; a hard
/// incompatibility bumps `manifest_version` and is caught by the bound above).
pub fn parseManifest(allocator: std.mem.Allocator, raw_z: [:0]const u8) !BackendManifestV2 {
    const header = try parseHeader(allocator, raw_z);
    const v = header.manifest_version;

    if (v < MINIMUM_MANIFEST_VERSION or v > SUPPORTED_MANIFEST_VERSION) {
        std.log.warn(
            "labelle-assembler: backend.manifest.v2.zon declares manifest_version {d}, " ++
                "but this assembler release supports manifest_version {d}..{d} " ++
                "(v1/legacy manifests are no longer a codegen input) — " ++
                "upgrade/downgrade the assembler or fix the manifest.",
            .{ v, MINIMUM_MANIFEST_VERSION, SUPPORTED_MANIFEST_VERSION },
        );
        return error.BackendManifestUnknownVersion;
    }

    // A removed target (`.platforms.ios`, `.frameworks.ios`,
    // `.system_libs.ios`, the `.ios` capability; #951): name it, instead of
    // the unknown field being dropped silently below.
    try removed_targets.checkBackendManifest(allocator, raw_z, V2_MANIFEST_NAME);
    // A release from before the labelle-gamepad plugin (`.gamepad_polling`,
    // `.value = .gamepad_enabled`; #954): name it, not a bare parse error.
    try @import("../removed_gamepad.zig").checkBackendManifest(raw_z, V2_MANIFEST_NAME);

    // An optional enum set to a tag from a NEWER assembler (#947): fall back
    // to the field's default with a warning, not a bare parse error.
    const rewritten = try defaultUnknownOptionalEnums(allocator, raw_z, V2_MANIFEST_NAME);
    defer if (rewritten) |r| allocator.free(r);
    const src = rewritten orelse raw_z;

    const m = zon_owned.fromSliceAlloc(BackendManifestV2, allocator, src, null, .{
        .ignore_unknown_fields = true,
    }) catch return error.BackendManifestParseError;
    if (m.requires) |r| if (r.badVersion()) |bad| {
        // Once: the manifest is read from several phases of one command.
        if (firstWarning(&.{ V2_MANIFEST_NAME, "requires", bad })) std.log.warn("labelle-assembler: {s}: `.requires` has `.at_least = \"{s}\"`, which is not a MAJOR.MINOR.PATCH version.", .{ V2_MANIFEST_NAME, bad });
        zon_owned.free(allocator, m);
        return error.BackendManifestParseError;
    };
    return m;
}

/// One unknown tag found by `defaultUnknownOptionalEnums`: the byte span of
/// its identifier token in the source.
const UnknownTag = struct {
    start: usize,
    len: usize,
};

/// Optional, defaulted enum fields of a v2 manifest (assembler#947). A tag
/// this assembler release does not know — a backend written for a NEWER
/// assembler that added a value — falls back to the field's default
/// (`.none`) with a warning, instead of failing the whole manifest. Required
/// enums (`loop_style`, `target`, ...) stay strict: they have no default to
/// fall back to.
fn isKnownOptionalTag(comptime E: type, tag: []const u8) bool {
    return std.meta.stringToEnum(E, tag) != null;
}

/// Rewrite every unknown tag of an optional manifest enum
/// (`platforms.<p>.preview_readback`, `platforms.<p>.lifecycle.preview`,
/// `platforms.<p>.lifecycle.android_register`) to `none`, logging one
/// warning per rewrite that names the platform, field and tag. Returns the
/// rewritten source (caller frees) or null when there is nothing to rewrite.
/// A source that does not parse returns null: the typed parse owns that
/// diagnostic.
pub fn defaultUnknownOptionalEnums(gpa: std.mem.Allocator, source: [:0]const u8, label: []const u8) !?[:0]u8 {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return null;
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return null;

    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |s| s,
        else => return null,
    };
    const platforms = structField(&zoir, root, "platforms") orelse return null;

    var found: std.ArrayList(UnknownTag) = .empty;
    defer found.deinit(gpa);

    for (platforms.names, 0..) |pname, i| {
        const entry = switch (platforms.vals.at(@intCast(i)).get(&zoir)) {
            .struct_literal => |s| s,
            else => continue,
        };
        const platform = pname.get(&zoir);
        // Only platforms this release knows: the typed parse drops any other
        // key (`ignore_unknown_fields`), so a warning about it would be noise.
        if (!isKnownPlatform(platform)) continue;
        try checkEnumField(gpa, &ast, &zoir, entry, "preview_readback", BackendManifestV2.PlatformEntry.PreviewReadback, platform, "", label, &found);
        if (structField(&zoir, entry, "lifecycle")) |lc| {
            try checkEnumField(gpa, &ast, &zoir, lc, "preview", BackendManifestV2.PlatformEntry.Lifecycle.Preview, platform, "lifecycle.", label, &found);
            try checkEnumField(gpa, &ast, &zoir, lc, "android_register", BackendManifestV2.PlatformEntry.Lifecycle.AndroidRegister, platform, "lifecycle.", label, &found);
        }
    }
    if (found.items.len == 0) return null;

    std.mem.sort(UnknownTag, found.items, {}, struct {
        fn lt(_: void, a: UnknownTag, b: UnknownTag) bool {
            return a.start < b.start;
        }
    }.lt);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var cursor: usize = 0;
    for (found.items) |t| {
        try out.appendSlice(gpa, source[cursor..t.start]);
        try out.appendSlice(gpa, "none");
        cursor = t.start + t.len;
    }
    try out.appendSlice(gpa, source[cursor..]);
    return try out.toOwnedSliceSentinel(gpa, 0);
}

/// Hashes of the fallback warnings already printed by this process. The
/// manifest is re-parsed from several phases of one command, and the same
/// "using the default" line once is enough (#947 review). A full table
/// just stops deduping; it never drops a warning.
var warned: [32]u64 = undefined;
var warned_len: usize = 0;

fn firstWarning(parts: []const []const u8) bool {
    var h = std.hash.Wyhash.init(0);
    for (parts) |part| {
        h.update(part);
        h.update("\x00");
    }
    const key = h.final();
    for (warned[0..warned_len]) |k| if (k == key) return false;
    if (warned_len < warned.len) {
        warned[warned_len] = key;
        warned_len += 1;
    }
    return true;
}

fn isKnownPlatform(name: []const u8) bool {
    inline for (comptime std.meta.fieldNames(BackendManifestV2.Platforms)) |f| {
        if (std.mem.eql(u8, name, f)) return true;
    }
    return false;
}

const ZoirStruct = @FieldType(std.zig.Zoir.Node, "struct_literal");

fn structField(zoir: *const std.zig.Zoir, s: ZoirStruct, name: []const u8) ?ZoirStruct {
    for (s.names, 0..) |n, i| {
        if (!std.mem.eql(u8, n.get(zoir), name)) continue;
        return switch (s.vals.at(@intCast(i)).get(zoir)) {
            .struct_literal => |inner| inner,
            else => null,
        };
    }
    return null;
}

fn checkEnumField(
    gpa: std.mem.Allocator,
    ast: *const std.zig.Ast,
    zoir: *const std.zig.Zoir,
    s: ZoirStruct,
    field: []const u8,
    comptime E: type,
    platform: []const u8,
    prefix: []const u8,
    label: []const u8,
    found: *std.ArrayList(UnknownTag),
) !void {
    for (s.names, 0..) |n, i| {
        if (!std.mem.eql(u8, n.get(zoir), field)) continue;
        const val = s.vals.at(@intCast(i));
        const tag = switch (val.get(zoir)) {
            .enum_literal => |t| t.get(zoir),
            else => return, // not an enum literal: the typed parse reports it
        };
        if (isKnownOptionalTag(E, tag)) return;
        if (firstWarning(&.{ label, platform, prefix, field, tag })) std.log.warn(
            "labelle-assembler: {s}: `.platforms.{s}.{s}{s} = .{s}` is not a value this " ++
                "assembler release knows; using the default `.none`. Upgrade the " ++
                "assembler to get the backend's `.{s}` behaviour.",
            .{ label, platform, prefix, field, tag, tag },
        );
        const tok = ast.nodeMainToken(val.getAstNode(zoir));
        try found.append(gpa, .{ .start = ast.tokenStart(tok), .len = ast.tokenSlice(tok).len });
        return;
    }
}

/// Load + header-first parse a NAMED manifest file from the resolved backend
/// package (design §6 step 1). `filename` is relative to the backend package
/// root — e.g. `"backend.manifest.v2.zon"`. Routed through
/// `backend_registry.resolveBackendPackage`. Caller frees the result via
/// `zon_owned.free`.
pub fn loadNamedManifest(
    allocator: std.mem.Allocator,
    cfg: ProjectConfig,
    project_dir: []const u8,
    filename: []const u8,
) !BackendManifestV2 {
    const pkg_dir = try backend_registry.resolveBackendPackage(allocator, cfg, project_dir);
    defer allocator.free(pkg_dir);

    const manifest_path = try std.fs.path.join(allocator, &.{ pkg_dir, filename });
    defer allocator.free(manifest_path);

    const raw = try std.Io.Dir.cwd().readFileAlloc(config.globalIo(), manifest_path, allocator, .limited(64 * 1024));
    defer allocator.free(raw);
    const raw_z = try allocator.dupeSentinel(u8, raw, 0);
    defer allocator.free(raw_z);

    return parseManifest(allocator, raw_z);
}

// ============================================================================
// Tests — parse + v1-passthrough + version-bound rejection (design §8 PR 1)
// ============================================================================

const testing = std.testing;

/// A faithful (abridged) synthetic v2 manifest exercising the full surface:
/// identity, capabilities, modules (with an explicit `root_alias`), base
/// `dep_options`, per-OS system_libs/frameworks, all four platform entries with
/// per-platform `dep_options`/artifacts/`link_libc`/`pic`/`root_build_deps`, and
/// a `build_hook`.
const synthetic_v2 =
    \\.{
    \\    .manifest_version = 2,
    \\    .dir_name = "demo",
    \\    .dep_name = "labelle_demo",
    \\    .id = "labelle.demo",
    \\    .capabilities = .{ .screenshots, .raw_gui_adapter, .audio_ogg },
    \\    .modules = .{
    \\        .{ .name = "gfx", .source = "src/gfx.zig" },
    \\        .{ .name = "input", .source = "src/input.zig" },
    \\    },
    \\    .dep_options = .{
    \\        .{ .name = "with_imgui", .value = .gui_is_imgui },
    \\    },
    \\    .system_libs = .{
    \\        .android = .{ "android", "log", "GLESv3", "EGL" },
    \\    },
    \\    .frameworks = .{
    \\        .desktop = .{ .macos = .{ "IOSurface", "CoreFoundation" } },
    \\    },
    \\    .platforms = .{
    \\        .desktop = .{
    \\            .entry = "templates/desktop.txt",
    \\            .loop_style = .callback,
    \\            .lifecycle = .{ .runner_module_var = true, .cleanup_callback = true, .imgui_dispatch = true },
    \\            .target = .native,
    \\            .artifacts = .{ .{ .name = "demo_clib" } },
    \\            .dep_options = .{
    \\                .{ .name = "probe_on", .value = .true_literal },
    \\                .{ .name = "probe_off", .value = .false_literal },
    \\            },
    \\            .package = .binary,
    \\        },
    \\        .android = .{
    \\            .entry = "templates/mobile.txt",
    \\            .loop_style = .callback,
    \\            .target = .resolved,
    \\            .pic = true,
    \\            .link_libc = true,
    \\            .artifacts = .{ .{ .name = "demo_clib", .pic = true } },
    \\            .dep_options = .{ .{ .name = "dont_link_system_libs", .value = .true_literal } },
    \\            .package = .{ .apk = .{ .manifest = "AndroidManifest.xml.tmpl" } },
    \\        },
    \\        .wasm = .{
    \\            .entry = "templates/wasm.txt",
    \\            .loop_style = .callback,
    \\            .target = .{ .triple = "wasm32-emscripten" },
    \\            .artifacts = .{ .{ .name = "demo_clib" } },
    \\            .root_build_deps = .{ .{ .name = "emsdk", .resolution = .builtin } },
    \\            .package = .{ .web = .{ .shell = null } },
    \\        },
    \\    },
    \\    .build_hook = "backend.hook.zig",
    \\}
;

/// An existing-style v1 manifest — NO `manifest_version` field, exactly the
/// shape a legacy `backend.manifest.zon` has.
const legacy_v1 =
    \\.{
    \\    .dir_name = "demo",
    \\    .dep_name = "labelle_demo",
    \\    .loop_style = .callback,
    \\    .main_loop_template = "templates/desktop.txt",
    \\    .build_fragments = .{ .backend_dep = "build_fragments/backend_dep.txt", .link = "build_fragments/link.txt" },
    \\    .params = .{ .backend_dep = .{ "with_imgui" }, .link = .{} },
    \\    .id = "labelle.demo",
    \\    .capabilities = .{ .screenshots, .wasm },
    \\}
;

fn dupeZ(src: []const u8) ![:0]const u8 {
    return testing.allocator.dupeSentinel(u8, src, 0);
}

test "BackendManifestV2: a synthetic v2 manifest parses with the right fields" {
    const src_z = try dupeZ(synthetic_v2);
    defer testing.allocator.free(src_z);

    const m = try zon_owned.fromSliceAlloc(BackendManifestV2, testing.allocator, src_z, null, .{
        .ignore_unknown_fields = true,
    });
    defer zon_owned.free(testing.allocator, m);

    try testing.expectEqual(@as(u8, 2), m.manifest_version);
    try testing.expectEqualStrings("demo", m.dir_name);
    try testing.expectEqualStrings("labelle_demo", m.dep_name);
    try testing.expectEqualStrings("labelle.demo", m.id.?);

    // capabilities carried forward (v1 negotiation retained in v2)
    try testing.expectEqual(@as(usize, 3), m.capabilities.?.len);
    try testing.expectEqual(config.Capability.screenshots, m.capabilities.?[0]);

    // modules + default root_alias (null → assembler derives backend_<name>)
    try testing.expectEqual(@as(usize, 2), m.modules.len);
    try testing.expectEqualStrings("gfx", m.modules[0].name);
    try testing.expect(m.modules[0].root_alias == null);
    try testing.expectEqualStrings("src/input.zig", m.modules[1].source);

    // base dep_options: only the universally-shared with_imgui
    try testing.expectEqual(@as(usize, 1), m.dep_options.len);
    try testing.expectEqualStrings("with_imgui", m.dep_options[0].name);
    try testing.expectEqual(BackendManifestV2.DepOption.ValueSource.gui_is_imgui, m.dep_options[0].value);

    // per-OS system libs + frameworks
    try testing.expectEqual(@as(usize, 4), m.system_libs.android.len);
    try testing.expectEqualStrings("GLESv3", m.system_libs.android[2]);
    try testing.expectEqual(@as(usize, 2), m.frameworks.desktop.macos.len);

    // desktop platform entry: native target, appended dep_options
    const desktop = m.platforms.desktop.?;
    try testing.expectEqual(BackendManifestV2.Target.native, desktop.target);
    try testing.expectEqual(BackendManifestV2.PlatformEntry.LoopStyle.callback, desktop.loop_style);
    try testing.expectEqual(@as(usize, 1), desktop.artifacts.len);
    try testing.expectEqualStrings("demo_clib", desktop.artifacts[0].name);
    try testing.expectEqual(@as(usize, 2), desktop.dep_options.len);
    try testing.expectEqual(BackendManifestV2.DepOption.ValueSource.false_literal, desktop.dep_options[1].value);
    try testing.expect(desktop.package == .binary);

    // desktop `.lifecycle` declaration parses (assembler#501): the callback
    // blocks the desktop entry template consumes.
    const desktop_lifecycle = desktop.lifecycle.?;
    try testing.expect(desktop_lifecycle.runner_module_var);
    try testing.expect(desktop_lifecycle.cleanup_callback);
    try testing.expect(desktop_lifecycle.imgui_dispatch);

    // android platform entry: resolved target, pic + link_libc, apk package
    const android = m.platforms.android.?;
    // `.lifecycle` is ABSENT on the android entry → null (additive default,
    // assembler#501): codegen keeps rejecting an undeclared callback external.
    try testing.expect(android.lifecycle == null);
    try testing.expectEqual(BackendManifestV2.Target.resolved, android.target);
    try testing.expect(android.pic);
    try testing.expect(android.link_libc);
    try testing.expect(android.artifacts[0].pic);
    try testing.expectEqual(BackendManifestV2.DepOption.ValueSource.true_literal, android.dep_options[0].value);
    try testing.expectEqualStrings("AndroidManifest.xml.tmpl", android.package.apk.manifest);

    // wasm platform entry: fixed triple + builtin-resolved emsdk root dep
    const wasm = m.platforms.wasm.?;
    try testing.expectEqualStrings("wasm32-emscripten", wasm.target.triple);
    try testing.expectEqual(@as(usize, 1), wasm.root_build_deps.len);
    try testing.expectEqualStrings("emsdk", wasm.root_build_deps[0].name);
    try testing.expect(wasm.root_build_deps[0].resolution == .builtin);
    try testing.expect(wasm.package.web.shell == null);

    try testing.expectEqualStrings("backend.hook.zig", m.build_hook.?);
}

test "parseHeader: reads the version off both v1 (absent → 1) and v2 shapes" {
    {
        const v1_z = try dupeZ(legacy_v1);
        defer testing.allocator.free(v1_z);
        const h = try parseHeader(testing.allocator, v1_z);
        try testing.expectEqual(@as(u8, 1), h.manifest_version);
    }
    {
        const v2_z = try dupeZ(synthetic_v2);
        defer testing.allocator.free(v2_z);
        const h = try parseHeader(testing.allocator, v2_z);
        try testing.expectEqual(@as(u8, 2), h.manifest_version);
    }
}

test "parseManifest: a v1/legacy field-less manifest is REJECTED (v2-only, #461)" {
    // The v1 splice + enum path were deleted (#461), so a field-less legacy
    // manifest (reads as manifest_version 1) is no longer a codegen input and
    // must be rejected the same way an unknown future version is.
    const v1_z = try dupeZ(legacy_v1);
    defer testing.allocator.free(v1_z);

    try testing.expectError(
        error.BackendManifestUnknownVersion,
        parseManifest(testing.allocator, v1_z),
    );
}

test "parseManifest: a v2 manifest parses into BackendManifestV2" {
    const v2_z = try dupeZ(synthetic_v2);
    defer testing.allocator.free(v2_z);

    const m = try parseManifest(testing.allocator, v2_z);
    defer zon_owned.free(testing.allocator, m);

    try testing.expectEqual(@as(u8, 2), m.manifest_version);
    try testing.expectEqualStrings("labelle.demo", m.id.?);
    try testing.expect(m.platforms.desktop != null);
}

test "parseManifest: the .apk recipe is accepted with or without .manifest (labelle-cli#405)" {
    // Released bgfx pins carry `.apk = .{ .manifest = ... }`; a backend
    // that drops the (never-read) field must parse too. Neither form reaches
    // the generated build.zig — `packager.emitPackage(.apk)` emits nothing.
    const without = try std.mem.replaceOwned(
        u8,
        testing.allocator,
        synthetic_v2,
        ".package = .{ .apk = .{ .manifest = \"AndroidManifest.xml.tmpl\" } },",
        ".package = .{ .apk = .{} },",
    );
    defer testing.allocator.free(without);
    try testing.expect(!std.mem.eql(u8, without, synthetic_v2));

    const cases = [_]struct { src: []const u8, want: []const u8 }{
        .{ .src = synthetic_v2, .want = "AndroidManifest.xml.tmpl" },
        .{ .src = without, .want = "" },
    };
    for (cases) |case| {
        const z = try dupeZ(case.src);
        defer testing.allocator.free(z);
        const m = try parseManifest(testing.allocator, z);
        defer zon_owned.free(testing.allocator, m);
        try testing.expectEqualStrings(case.want, m.platforms.android.?.package.apk.manifest);
    }
}

test "parseManifest: rejects manifest_version > SUPPORTED with a clear error" {
    const src =
        \\.{
        \\    .manifest_version = 99,
        \\    .dir_name = "future",
        \\    .dep_name = "labelle_future",
        \\    .modules = .{},
        \\    .platforms = .{},
        \\}
    ;
    const src_z = try dupeZ(src);
    defer testing.allocator.free(src_z);

    try testing.expectError(
        error.BackendManifestUnknownVersion,
        parseManifest(testing.allocator, src_z),
    );
}

test "parseManifest: rejects manifest_version < 1 (zero) with a clear error" {
    // manifest_version = 0 is not a real schema version — flagged the same way
    // as an unknown future version (mirrors plugin_manifest.zig).
    const src =
        \\.{
        \\    .manifest_version = 0,
        \\    .dir_name = "bogus",
        \\    .dep_name = "labelle_bogus",
        \\}
    ;
    const src_z = try dupeZ(src);
    defer testing.allocator.free(src_z);

    try testing.expectError(
        error.BackendManifestUnknownVersion,
        parseManifest(testing.allocator, src_z),
    );
}

test "parseManifest: a malformed manifest surfaces BackendManifestParseError" {
    const src =
        \\.{
        \\    .manifest_version = 2
        \\    .dir_name = "oops"   // missing comma above
        \\}
    ;
    const src_z = try dupeZ(src);
    defer testing.allocator.free(src_z);

    try testing.expectError(
        error.BackendManifestParseError,
        parseManifest(testing.allocator, src_z),
    );
}

test "parseManifest: a manifest that still declares ios fails with BackendManifestDeclaresRemovedTarget (#951)" {
    const srcs = [_][]const u8{
        ".{ .manifest_version = 2, .dir_name = \"d\", .dep_name = \"labelle_d\", .modules = .{}, .platforms = .{ .ios = .{ .entry = \"t.txt\", .loop_style = .callback, .target = .resolved, .package = .binary } } }",
        ".{ .manifest_version = 2, .dir_name = \"d\", .dep_name = \"labelle_d\", .modules = .{}, .frameworks = .{ .ios = .{ \"UIKit\" } } }",
        ".{ .manifest_version = 2, .dir_name = \"d\", .dep_name = \"labelle_d\", .modules = .{}, .system_libs = .{ .ios = .{} } }",
        ".{ .manifest_version = 2, .dir_name = \"d\", .dep_name = \"labelle_d\", .modules = .{}, .capabilities = .{ .ios } }",
    };
    for (srcs) |src| {
        const z = try dupeZ(src);
        defer testing.allocator.free(z);
        try testing.expectError(error.BackendManifestDeclaresRemovedTarget, parseManifest(testing.allocator, z));
    }
}

fn replaceInFixture(from: []const u8, to: []const u8) ![:0]const u8 {
    const replaced = try std.mem.replaceOwned(u8, testing.allocator, synthetic_v2, from, to);
    defer testing.allocator.free(replaced);
    try testing.expect(!std.mem.eql(u8, replaced, synthetic_v2));
    return dupeZ(replaced);
}

test "parseManifest: an unknown preview_readback tag falls back to .none (#947)" {
    const src = try replaceInFixture(
        "            .package = .binary,",
        "            .package = .binary,\n            .preview_readback = .from_a_newer_assembler,",
    );
    defer testing.allocator.free(src);

    const m = try parseManifest(testing.allocator, src);
    defer zon_owned.free(testing.allocator, m);

    const desktop = m.platforms.desktop.?;
    try testing.expectEqual(BackendManifestV2.PlatformEntry.PreviewReadback.none, desktop.preview_readback);
    // The rest of the entry is untouched by the rewrite.
    try testing.expectEqual(BackendManifestV2.PlatformEntry.LoopStyle.callback, desktop.loop_style);
    try testing.expect(desktop.lifecycle.?.cleanup_callback);
    try testing.expectEqualStrings("templates/desktop.txt", desktop.entry);
}

test "parseManifest: unknown lifecycle.preview / android_register tags fall back to .none (#947)" {
    const src = try replaceInFixture(
        ".lifecycle = .{ .runner_module_var = true, .cleanup_callback = true, .imgui_dispatch = true },",
        ".lifecycle = .{ .runner_module_var = true, .cleanup_callback = true, .imgui_dispatch = true, .preview = .future_preview, .android_register = .@\"future shell\" },",
    );
    defer testing.allocator.free(src);

    const m = try parseManifest(testing.allocator, src);
    defer zon_owned.free(testing.allocator, m);

    const lc = m.platforms.desktop.?.lifecycle.?;
    try testing.expectEqual(BackendManifestV2.PlatformEntry.Lifecycle.Preview.none, lc.preview);
    try testing.expectEqual(BackendManifestV2.PlatformEntry.Lifecycle.AndroidRegister.none, lc.android_register);
    try testing.expect(lc.imgui_dispatch);
    try testing.expect(lc.cleanup_callback);
}

test "parseManifest: a KNOWN optional enum tag is kept as declared (#947)" {
    const src = try replaceInFixture(
        "            .package = .binary,",
        "            .package = .binary,\n            .preview_readback = .window_preview_pbo,",
    );
    defer testing.allocator.free(src);
    try testing.expect(try defaultUnknownOptionalEnums(testing.allocator, src, "test") == null);

    const m = try parseManifest(testing.allocator, src);
    defer zon_owned.free(testing.allocator, m);
    try testing.expectEqual(
        BackendManifestV2.PlatformEntry.PreviewReadback.window_preview_pbo,
        m.platforms.desktop.?.preview_readback,
    );
}

test "defaultUnknownOptionalEnums: a platform this release does not know is left to the typed parse (#947 review)" {
    const src = try replaceInFixture(
        "    .platforms = .{\n",
        "    .platforms = .{\n        .future_os = .{ .preview_readback = .from_a_newer_assembler },\n",
    );
    defer testing.allocator.free(src);
    try testing.expect(try defaultUnknownOptionalEnums(testing.allocator, src, "test") == null);

    const m = try parseManifest(testing.allocator, src);
    defer zon_owned.free(testing.allocator, m);
    try testing.expect(m.platforms.desktop != null);
}

test "parseManifest: .requires and .game_materials parse, and default to absent (#1052)" {
    const src = try replaceInFixture(
        "    .build_hook = \"backend.hook.zig\",",
        "    .build_hook = \"backend.hook.zig\",\n    .game_materials = true,\n    .requires = .{ .core = .{ .at_least = \"3.2.0\", .why = \"w\" }, .android = .{ .assembler = .{ .at_least = \"0.145.0\", .why = \"x\" } } },",
    );
    defer testing.allocator.free(src);
    const m = try parseManifest(testing.allocator, src);
    defer zon_owned.free(testing.allocator, m);
    try testing.expect(m.game_materials);
    try testing.expectEqualStrings("3.2.0", m.requires.?.core.?.at_least);
    try testing.expect(m.requires.?.core_recommended == null);
    try testing.expect(m.requires.?.android.provider == null);
    try testing.expectEqualStrings("0.145.0", m.requires.?.android.assembler.?.at_least);

    const plain_z = try dupeZ(synthetic_v2);
    defer testing.allocator.free(plain_z);
    const plain = try parseManifest(testing.allocator, plain_z);
    defer zon_owned.free(testing.allocator, plain);
    try testing.expect(plain.requires == null and !plain.game_materials);
}

test "parseManifest: a .requires floor that is not a version is refused (#1052)" {
    for ([_][]const u8{ "main", "3.2", "1_0.2.3", "3.2.0-rc.1", "v3.2.0", "" }) |bad| {
        const with = try testing.allocator.print("    .build_hook = \"backend.hook.zig\",\n    .requires = .{{ .core = .{{ .at_least = \"{s}\", .why = \"w\" }} }},", .{bad});
        defer testing.allocator.free(with);
        const src = try replaceInFixture("    .build_hook = \"backend.hook.zig\",", with);
        defer testing.allocator.free(src);
        try testing.expectError(error.BackendManifestParseError, parseManifest(testing.allocator, src));
    }
}

test "firstWarning: the same fallback warning prints once per process (#947 review)" {
    const a = [_][]const u8{ "m", "desktop", "", "preview_readback", "firstwarning_test_tag" };
    const b = [_][]const u8{ "m", "desktop", "", "preview_readback", "firstwarning_other_tag" };
    try testing.expect(firstWarning(&a));
    try testing.expect(!firstWarning(&a));
    try testing.expect(firstWarning(&b));
}

test "parseManifest: an unknown REQUIRED enum (loop_style) still fails (#947)" {
    const src = try replaceInFixture(
        "            .entry = \"templates/desktop.txt\",\n            .loop_style = .callback,",
        "            .entry = \"templates/desktop.txt\",\n            .loop_style = .from_a_newer_assembler,",
    );
    defer testing.allocator.free(src);
    try testing.expectError(error.BackendManifestParseError, parseManifest(testing.allocator, src));
}

test "HookContext + HOOK_ABI_VERSION: type surface is stable (compile-time only)" {
    // Types-only in PR 1: assert the ABI constant and that the required Android
    // field is nullable-but-present. No hook is imported or invoked.
    try testing.expectEqual(@as(u8, 2), HOOK_ABI_VERSION);
    const FieldType = @FieldType(HookContext, "android_target_sdk");
    try testing.expectEqual(?u32, FieldType);
    try testing.expectEqual(?[]const u8, @FieldType(HookContext, "ios_sdk_path"));
}
