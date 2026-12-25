//! Cross-package version FLOORS — the one place the assembler knows which
//! backend/core and core/engine/gfx pairings cannot be shipped together.
//!
//! Two tables live here, moved out of `init_cmd.zig` (#739) so every door
//! that writes or resolves a pin runs the SAME validator instead of
//! growing a second copy:
//!
//!   * `bgfx_core_floors`  — what the resolved bgfx provider requires of
//!     `.core_version` (#731/#736).
//!   * `trio_floors`       — core ⇄ engine ⇄ gfx coherence (#733).
//!
//! The doors, all through `enforce` / the `*Violation` functions below:
//!
//!   * `init`              — refuses a bad `--backend`/`--core-version`/
//!     `--engine-version`/`--gfx-version` before a file is written.
//!   * `generate` / `check`— the only place the RESOLVED backend package
//!     (an explicit `.backend_package`, or the builtin provider the
//!     `.backend` tag is shorthand for) and `.core_version` are both in
//!     hand; `init` has no `--backend-package` flag, so an explicit
//!     package is reachable ONLY here (#739).
//!   * `upgrade`           — validates the PROSPECTIVE pins before the
//!     rewrite lands, so a bump cannot move `.core_version` below the
//!     floor of the backend the project already pins (#739).
//!
//! A backend release that declares `.requires` in its manifest carries its
//! own core and platform floors, and those replace the two per-backend
//! tables here (#1052). The `*With` functions take them; the doors read them
//! through `provider_requires.Source`. The tables stay for the releases
//! published before the field.
//!
//! Severity split (#736): a `compile_break` refuses — the pairing cannot
//! build at all, and the alternative is a `@compileError` deep inside a
//! dependency; a `curated` floor warns and proceeds — it builds, it is
//! just not the pairing the backend was released against.

const std = @import("std");
const zon_owned = @import("zon_owned.zig");
const config = @import("config.zig");
const Requires = @import("codegen/manifest_v2.zig").BackendManifestV2.Requires;

/// The pin comparison lives in `config` (PR #733) so the generate-time
/// materials contract gate shares it; the guards below keep the short name.
const pinAtLeast = config.pinAtLeast;

// ── backend ⇄ core floor validation ──────────────────────────────────
//
// PRODUCTION check, not a test helper (#736 review): `checkTrioFloors`
// below guards the DEFAULTS `build.zig` bakes in, but `init` also takes
// `--backend=` and `--core-version=` from the user, and nothing stopped
// `labelle init --backend=bgfx --core-version=1.26.0` from writing a
// project that dies inside the backend at the first `labelle build` — the
// exact standalone failure #731 shipped in its examples, reachable through
// the front door. The table is the ONE place the bgfx floors live; the
// test helper further down exercises this same code, so the two cannot
// drift.

pub const FloorSeverity = enum {
    /// An older core fails to COMPILE inside the backend.
    compile_break,
    /// The pairing builds, but is not the one the backend was released
    /// against — the scaffold default never picks it, an explicit
    /// `--core-version` gets a warning.
    curated,
};

/// One floor the builtin bgfx provider puts on the project's core.
const BackendCoreFloor = struct {
    backend_at_least: []const u8,
    core_at_least: []const u8,
    severity: FloorSeverity,
    /// Why, in the words the diagnostic prints.
    why: []const u8,
};

/// Strictest first. `providerCoreFloorViolation` reports the hard floor
/// when one is violated (that is the actionable one), else the strictest
/// curated floor; either way the diagnostic recommends the strictest core.
///
/// bgfx >= 0.15.0 floors core >= 1.28.0 — a COMPILE break: the backend's
/// `src/gfx/types.zig` types a struct field as `core.BackendTextureId`
/// (core#328 phase 3), which is analyzed eagerly, so an older core dies
/// inside the backend with "root source file struct 'root' has no member
/// named 'BackendTextureId'". That is exactly how #731's examples (core
/// 1.26.0 + bgfx 0.20.0) failed a standalone `labelle build`.
///
/// bgfx >= 0.20.0 floors core >= 1.32.0 — a CURATED floor, like the gfx
/// 1.28 one in `checkTrioFloors`: 0.20.0 does compile against core 1.28.0
/// (its v1.32.0 `PixelWaterDraw` / `PIXEL_WATER_*` names are reached only
/// through `@hasField(MaterialEffect, "pixel_water")`-gated paths or lazy
/// top-level aliases — verified standalone), but 1.32.0 is the core it was
/// released against (its build.zig.zon) and the only core on which the
/// pixel_water effect the default backend ships is reachable. The scaffold
/// pairs the default backend with the core it was released against, not
/// merely one it happens to compile on.
///
/// bgfx >= 0.21.0 floors core >= 2.0.0 — a COMPILE break (PR #733): the
/// first contract-v2 backend dropped the PixelWater contract and names
/// core's `shader_material` contract with no `@hasDecl` probe, and asserts
/// `MATERIAL_CONTRACT_VERSION == 2`; core 2.0.0 is the release that
/// declares both. The scaffold trio (core 2.0.0 / gfx 2.0.0 / engine
/// 3.0.0) and this default moved together for that reason.
///
/// bgfx >= 0.26.0 floors core >= 2.1.0 — a COMPILE break: the material
/// submit path (`materialBlendState`) switches exhaustively over core's
/// shader-material `Blend` with a `.modulate2x` arm, a tag only core
/// >= 2.1.0 declares (labelle-bgfx#137; the backend's build.zig.zon pins
/// core 2.1.0 from 0.26.0 on). The builtin provider default is 0.30.0 and
/// the scaffold trio's core is 2.1.0 — they move together.
///
/// bgfx >= 0.55.0 floors core >= 3.2.0 — a COMPILE break: the video player
/// and the YUV uniform import core's `video_frames` (`ColorSpace`, `yuv`,
/// `planes`; labelle-bgfx#302, labelle-core#97), a file core 3.1.0 does not
/// have. The backend's build.zig.zon pins core 3.2.0 from 0.55.0 on, and the
/// scaffold core moved to 3.2.0 with the 0.56.0 default (#954).
const bgfx_core_floors = [_]BackendCoreFloor{
    .{
        .backend_at_least = "0.55.0",
        .core_at_least = "3.2.0",
        .severity = .compile_break,
        .why = "the backend's video player imports core's `video_frames`, which only core >= 3.2.0 ships — it fails to compile",
    },
    .{
        .backend_at_least = "0.26.0",
        .core_at_least = "2.1.0",
        .severity = .compile_break,
        .why = "the backend's material blend switch names core's `Blend.modulate2x`, which only core >= 2.1.0 declares — it fails to compile",
    },
    .{
        .backend_at_least = "0.21.0",
        .core_at_least = "2.0.0",
        .severity = .compile_break,
        .why = "the backend names core's `shader_material` contract ungated and asserts material contract v2, which only core >= 2.0.0 declares — it fails to compile",
    },
    .{
        .backend_at_least = "0.20.0",
        .core_at_least = "1.32.0",
        .severity = .curated,
        .why = "its pixel_water effect is unreachable on an older core",
    },
    .{
        .backend_at_least = "0.15.0",
        .core_at_least = "1.28.0",
        .severity = .compile_break,
        .why = "the backend types a struct field as `core.BackendTextureId`, which an older core lacks — it fails to compile",
    },
};

/// A backend/core pairing that violates a floor, with everything the
/// user-facing diagnostic names.
pub const FloorViolation = struct {
    backend: []const u8,
    backend_version: []const u8,
    core_version: []const u8,
    core_floor: []const u8,
    /// The strictest floor for this backend — what to pass instead.
    recommended_core: []const u8,
    severity: FloorSeverity,
    why: []const u8,

    /// The diagnostic, rendered into `buf`. Names the backend and its real
    /// provider version, the floor violated, the core requested, why, and
    /// the core to pass instead.
    pub fn describe(self: FloorViolation, buf: []u8) []const u8 {
        // "requires" only when it is a compile break; a curated floor that
        // still builds says what it is, so the warning does not contradict
        // the scaffold that follows it.
        const verb: []const u8 = switch (self.severity) {
            .compile_break => "requires",
            .curated => "is released against",
        };
        return std.mem.print(
            buf,
            "{s} {s} {s} labelle-core >= {s}; got {s} ({s}). Pass --core-version={s}, the core it was released against.",
            .{ self.backend, self.backend_version, verb, self.core_floor, self.core_version, self.why, self.recommended_core },
        ) catch "backend/core version floor violated (diagnostic too long to render)";
    }
};

/// The floor the BUILTIN provider for `backend_name` puts on `core_version`,
/// or null when the pairing is fine. Reads the real `builtinProvider`
/// default, so a provider bump moves the check with it. A backend name the
/// enum does not know, a backend with no versioned provider, and a core pin
/// that is not a release version (`local:…`, resolved elsewhere) are all
/// "fine" here — they are other checks' business.
pub fn backendCoreFloorViolation(backend_name: []const u8, core_version: []const u8) error{UnparsableVersionPin}!?FloorViolation {
    const backend = std.meta.stringToEnum(config.Backend, backend_name) orelse return null;
    const provider = config.ProjectConfig.builtinProvider(backend) orelse return null;
    return providerCoreFloorViolation(backend, provider.version, core_version);
}

/// `backendCoreFloorViolation` with the provider version supplied — the
/// seam the table tests use, so the floors are exercised by exactly the
/// code `init` runs.
fn providerCoreFloorViolation(backend: config.Backend, backend_version: []const u8, core_version: []const u8) error{UnparsableVersionPin}!?FloorViolation {
    const floors: []const BackendCoreFloor = switch (backend) {
        .bgfx => &bgfx_core_floors,
        else => return null,
    };
    if (!config.isTagVersion(core_version)) return null;

    var worst: ?FloorViolation = null;
    for (floors) |f| {
        if (!try pinAtLeast(backend_version, f.backend_at_least)) continue;
        if (try pinAtLeast(core_version, f.core_at_least)) continue;
        const v: FloorViolation = .{
            .backend = @tagName(backend),
            .backend_version = backend_version,
            .core_version = core_version,
            .core_floor = f.core_at_least,
            .recommended_core = floors[0].core_at_least,
            .severity = f.severity,
            .why = f.why,
        };
        // A compile break beats a curated floor; among equals, keep the
        // strictest (first).
        if (worst == null or (v.severity == .compile_break and worst.?.severity != .compile_break)) worst = v;
    }
    return worst;
}

// ── backend ⇄ platform provider / assembler floors (labelle-bgfx#303) ──
//
// From labelle-bgfx 0.57.0 bgfx builds for Android only through the
// `android` platform provider: labelle-android's NativeActivity runtime
// (>= 0.11.0) behind platform provider contract v1, which the assembler
// implements from 0.144.0 (forwarding `.platform_options`, injecting
// `platform_provider`, labelle-assembler#996). An older pin of either breaks
// the Android build, so both are compile breaks.
//
// Judged only for an Android project (`targetsAndroid`: the selected
// platform is android, the labelle-android plugin is declared, or
// project.labelle has an `.android` block) and only
// where the project pins them as releases: a desktop-only project builds on
// any contract-v1-less assembler, bgfx's own build stops an Android build
// without the provider (naming both floors), and an unset or `local:`
// `.assembler_version` is resolved elsewhere.

/// What a backend floor applies to, besides core.
pub const PlatformRequirement = enum {
    /// The official `android` platform provider plugin (labelle-android).
    android_provider,
    /// The project's `.assembler_version`.
    assembler,

    fn label(self: PlatformRequirement) []const u8 {
        return switch (self) {
            .android_provider => "labelle-android",
            .assembler => "labelle-assembler",
        };
    }
};

const BackendPlatformFloor = struct {
    backend_at_least: []const u8,
    requires: PlatformRequirement,
    floor: []const u8,
    why: []const u8,
};

const bgfx_platform_floors = [_]BackendPlatformFloor{
    .{
        .backend_at_least = "0.57.0",
        .requires = .android_provider,
        .floor = "0.11.0",
        .why = "bgfx's Android path runs on labelle-android's NativeActivity runtime behind `core.platform`, first shipped in labelle-android 0.11.0",
    },
    .{
        .backend_at_least = "0.57.0",
        .requires = .assembler,
        .floor = "0.144.0",
        .why = "bgfx's Android build needs platform provider contract v1 (the provider's NDK options forwarded, `platform_provider` injected), first in labelle-assembler 0.144.0",
    },
    // Last, so a project that also trips the 0.57.0 rules hears those first
    // (they name the older threshold, the one to stay below).
    .{
        .backend_at_least = "0.58.0",
        .requires = .assembler,
        .floor = "0.145.0",
        .why = "bgfx 0.58.0 drops `backendContext()`, which an older assembler's generated Android code calls unconditionally; labelle-assembler 0.145.0 calls it only when it exists (#1002)",
    },
};

/// The official labelle-android remote, compared through `config.sameRemote`.
pub const android_provider_repo = "github.com/labelle-toolkit/labelle-android";

/// A backend pin that needs a newer provider or assembler pin.
pub const PlatformViolation = struct {
    backend: []const u8,
    backend_version: []const u8,
    /// The backend version the rule starts at: every pin below it is free of
    /// it. Null when the floor comes from the release's own manifest, which
    /// says nothing about other releases.
    backend_at_least: ?[]const u8,
    requires: PlatformRequirement,
    pinned: []const u8,
    floor: []const u8,
    why: []const u8,

    pub fn describe(self: PlatformViolation, buf: []u8) []const u8 {
        const fix: []const u8 = switch (self.requires) {
            .android_provider => "Pin the `android` plugin (labelle-android) to",
            .assembler => "Set .assembler_version to",
        };
        return std.mem.print(
            buf,
            "{s} {s} requires {s} >= {s}; got {s} ({s}). {s} {s} or newer.",
            .{ self.backend, self.backend_version, self.requires.label(), self.floor, self.pinned, self.why, fix, self.floor },
        ) catch "backend platform floor violated (diagnostic too long to render)";
    }
};

/// Does the project build for Android? The selected platform is android
/// (`.platform = .android` in project.labelle, or `generate --platform
/// android` / `--target android` and `describe --target android`, which
/// write it into `cfg.platform` before the floors run), the labelle-android
/// plugin is declared, or project.labelle carries an `.android` block.
pub fn targetsAndroid(cfg: config.ProjectConfig) bool {
    if (cfg.platform == .android) return true;
    if (cfg.android != null) return true;
    for (cfg.plugins) |p| if (config.sameRemote(p.repo, android_provider_repo)) return true;
    return false;
}

/// The pin `requires` names in `cfg`, or null when the project does not pin
/// it as a release.
fn platformPin(cfg: config.ProjectConfig, requires: PlatformRequirement) ?[]const u8 {
    const pin: []const u8 = switch (requires) {
        .android_provider => blk: {
            for (cfg.plugins) |p| {
                if (config.sameRemote(p.repo, android_provider_repo)) break :blk p.version;
            }
            return null;
        },
        .assembler => cfg.assembler_version orelse return null,
    };
    return if (config.isTagVersion(pin)) pin else null;
}

/// The first platform floor the project's resolved official backend puts on
/// its provider or assembler pin, or null when every pinned one is fine.
pub fn configPlatformFloorViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?PlatformViolation {
    return configPlatformFloorViolationWith(cfg, null);
}

/// `configPlatformFloorViolation`, judged by the backend's own `.requires`
/// when it declares one.
pub fn configPlatformFloorViolationWith(cfg: config.ProjectConfig, requires: ?Requires) error{UnparsableVersionPin}!?PlatformViolation {
    if (requires) |r| {
        if (!targetsAndroid(cfg)) return null;
        const bp = cfg.effectiveBackendPackage() orelse return null;
        const own = [_]struct { PlatformRequirement, ?Requires.Floor }{
            .{ .android_provider, r.android.provider },
            .{ .assembler, r.android.assembler },
        };
        for (own) |entry| {
            const what, const opt = entry;
            const f = opt orelse continue;
            const pin = platformPin(cfg, what) orelse continue;
            if (try pinAtLeast(pin, f.at_least)) continue;
            return .{
                .backend = bp.name,
                .backend_version = shownVersion(bp),
                .backend_at_least = null,
                .requires = what,
                .pinned = pin,
                .floor = f.at_least,
                .why = shortWhy(f.why),
            };
        }
        return null;
    }
    if (!targetsAndroid(cfg)) return null;
    const bp = cfg.effectiveBackendPackage() orelse return null;
    const backend = officialBackendOf(bp) orelse return null;
    if (!config.isTagVersion(bp.version)) return null;
    const floors: []const BackendPlatformFloor = switch (backend) {
        .bgfx => &bgfx_platform_floors,
        else => return null,
    };
    for (floors) |f| {
        if (!try pinAtLeast(bp.version, f.backend_at_least)) continue;
        const pin = platformPin(cfg, f.requires) orelse continue;
        if (try pinAtLeast(pin, f.floor)) continue;
        return .{
            .backend = @tagName(backend),
            .backend_version = bp.version,
            .backend_at_least = f.backend_at_least,
            .requires = f.requires,
            .pinned = pin,
            .floor = f.floor,
            .why = f.why,
        };
    }
    return null;
}

// ── core ⇄ backend floors (labelle-core#90) ──────────────────────────
//
// The other direction from `bgfx_core_floors`: a core release that needs a
// newer backend. labelle-core 4.0.0 deletes `AndroidBackendContext`, and
// labelle-bgfx < 0.58.0 still returns one from `backendContext()`, which
// the generated Android code calls when it exists — so an Android game on
// core 4.0.0 and bgfx < 0.58.0 fails to compile. A desktop build never
// references it (bgfx's `input.android` is an empty struct there), so the
// floor is judged for Android projects only (`targetsAndroid`).

const CoreBackendFloor = struct {
    core_at_least: []const u8,
    backend: config.Backend,
    backend_at_least: []const u8,
    android_only: bool,
    why: []const u8,
};

const core_backend_floors = [_]CoreBackendFloor{
    .{
        .core_at_least = "4.0.0",
        .backend = .bgfx,
        .backend_at_least = "0.58.0",
        .android_only = true,
        .why = "core 4.0.0 deletes `AndroidBackendContext`, which an older bgfx's `backendContext()` returns to the generated Android code",
    },
};

/// A core pin that needs a newer official backend. Always a compile break.
pub const CoreBackendViolation = struct {
    core_version: []const u8,
    core_at_least: []const u8,
    backend: []const u8,
    backend_version: []const u8,
    floor: []const u8,
    android_only: bool,
    why: []const u8,

    pub fn describe(self: CoreBackendViolation, buf: []u8) []const u8 {
        return std.mem.print(
            buf,
            "labelle-core {s} requires labelle-{s} >= {s}{s}; got {s} ({s}). Run `labelle-assembler upgrade backend`, or pin labelle-{s} {s} or newer.",
            .{ self.core_version, self.backend, self.floor, if (self.android_only) " on Android" else "", self.backend_version, self.why, self.backend, self.floor },
        ) catch "core/backend version floor violated (diagnostic too long to render)";
    }
};

/// The first core ⇄ backend floor the project's core pin puts on its
/// official backend pin, or null. A core or backend pin that is not a
/// release version, and a third-party provider, are other checks' business.
pub fn configCoreBackendFloorViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?CoreBackendViolation {
    if (!config.isTagVersion(cfg.core_version)) return null;
    const bp = cfg.effectiveBackendPackage() orelse return null;
    const backend = officialBackendOf(bp) orelse return null;
    if (!config.isTagVersion(bp.version)) return null;
    for (core_backend_floors) |f| {
        if (f.backend != backend) continue;
        if (f.android_only and !targetsAndroid(cfg)) continue;
        if (!try pinAtLeast(cfg.core_version, f.core_at_least)) continue;
        if (try pinAtLeast(bp.version, f.backend_at_least)) continue;
        return .{
            .core_version = cfg.core_version,
            .core_at_least = f.core_at_least,
            .backend = @tagName(backend),
            .backend_version = bp.version,
            .floor = f.backend_at_least,
            .android_only = f.android_only,
            .why = f.why,
        };
    }
    return null;
}

// ── minimum supported releases (#986) ─────────────────────────────────
//
// Releases this assembler no longer generates for at all. Each still speaks
// a contract the assembler only keeps alive through compatibility shims:
// the pre-0.52 bgfx / pre-0.8 wgpu wasm template declares the editor-preview
// holes `{{editor_bind}}` / `{{editor_sim_open}}` / `{{editor_sim_close}}`
// (removed in labelle-bgfx#278 / labelle-wgpu#23), and a pre-6.0 engine
// still `emitSync`s `engine__editor_plugin_command` (removed in
// labelle-engine#950). Refusing them is what lets #931 drop the empty hole
// fills and the force-kept event. Always a compile break.

/// What a minimum-release floor is about.
pub const MinimumPackage = enum { backend, engine };

pub const MinimumReleaseFloor = struct {
    package: MinimumPackage,
    /// Only for `.backend`: which official provider the floor applies to.
    backend: ?config.Backend = null,
    at_least: []const u8,
    why: []const u8,
};

pub const minimum_release_floors = [_]MinimumReleaseFloor{
    .{ .package = .backend, .backend = .bgfx, .at_least = "0.52.0", .why = "older releases declare the removed editor-preview wasm holes (labelle-bgfx#278)" },
    .{ .package = .backend, .backend = .wgpu, .at_least = "0.8.0", .why = "older releases declare the removed editor-preview wasm holes (labelle-wgpu#23)" },
    .{ .package = .engine, .at_least = "6.0.0", .why = "older releases still emit the removed engine__editor_plugin_command event (labelle-engine#950)" },
};

pub const MinimumViolation = struct {
    package: MinimumPackage,
    /// `"bgfx"` / `"wgpu"` for a backend, `"engine"` for the engine.
    name: []const u8,
    version: []const u8,
    floor: []const u8,
    why: []const u8,

    pub fn describe(self: MinimumViolation, buf: []u8) []const u8 {
        return switch (self.package) {
            .backend => std.mem.print(
                buf,
                "labelle-{s} {s} is below the minimum supported release {s} ({s}). Run `labelle-assembler upgrade backend`, or pin labelle-{s} {s} or newer.",
                .{ self.name, self.version, self.floor, self.why, self.name, self.floor },
            ),
            .engine => std.mem.print(
                buf,
                "labelle-engine {s} is below the minimum supported release {s} ({s}). Run `labelle-assembler upgrade engine` (or `upgrade all`), or pin .engine_version {s} or newer.",
                .{ self.version, self.floor, self.why, self.floor },
            ),
        } catch "minimum supported release violated (diagnostic too long to render)";
    }
};

/// The minimum-release floor an official backend provider pin violates, or
/// null. A third-party provider and a non-release pin are left alone.
pub fn backendMinimumViolation(bp: config.PluginDep) error{UnparsableVersionPin}!?MinimumViolation {
    const backend = officialBackendOf(bp) orelse return null;
    if (!config.isTagVersion(bp.version)) return null;
    for (minimum_release_floors) |f| {
        if (f.package != .backend or f.backend.? != backend) continue;
        if (try pinAtLeast(bp.version, f.at_least)) continue;
        return .{ .package = .backend, .name = @tagName(backend), .version = bp.version, .floor = f.at_least, .why = f.why };
    }
    return null;
}

/// The minimum-release floor an engine pin violates, or null. A pin that is
/// not a release version (`local:`, a branch) is left alone.
pub fn engineMinimumViolation(engine_version: []const u8) error{UnparsableVersionPin}!?MinimumViolation {
    if (!config.isTagVersion(engine_version)) return null;
    for (minimum_release_floors) |f| {
        if (f.package != .engine) continue;
        if (try pinAtLeast(engine_version, f.at_least)) continue;
        return .{ .package = .engine, .name = "engine", .version = engine_version, .floor = f.at_least, .why = f.why };
    }
    return null;
}

/// `backendMinimumViolation` on the project's resolved backend package.
pub fn configBackendMinimumViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?MinimumViolation {
    const bp = cfg.effectiveBackendPackage() orelse return null;
    return backendMinimumViolation(bp);
}

test "minimum supported releases: bgfx 0.52.0, wgpu 0.8.0, engine 6.0.0 — #986" {
    const bgfx = "github.com/labelle-toolkit/labelle-bgfx";
    try std.testing.expect((try backendMinimumViolation(.{ .name = "bgfx", .repo = bgfx, .version = "0.52.0" })) == null);
    try std.testing.expect((try backendMinimumViolation(.{ .name = "bgfx", .repo = bgfx, .version = "0.58.0" })) == null);
    const b = (try backendMinimumViolation(.{ .name = "bgfx", .repo = "https://github.com/labelle-toolkit/labelle-bgfx.git", .version = "0.51.9" })) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bgfx", b.name);
    try std.testing.expectEqualStrings("0.52.0", b.floor);
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, b.describe(&buf), "labelle-bgfx 0.51.9 is below the minimum supported release 0.52.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, b.describe(&buf), "pin labelle-bgfx 0.52.0 or newer") != null);

    const wgpu = config.ProjectConfig.builtinProvider(.wgpu).?;
    try std.testing.expect((try backendMinimumViolation(.{ .name = "wgpu", .repo = wgpu.repo, .version = "0.8.0" })) == null);
    const w = (try backendMinimumViolation(.{ .name = "wgpu", .repo = wgpu.repo, .version = "0.7.3" })) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("wgpu", w.name);
    try std.testing.expectEqualStrings("0.8.0", w.floor);

    // A third-party provider and a non-release pin are not judged.
    try std.testing.expect((try backendMinimumViolation(.{ .name = "acme", .repo = "github.com/acme/bgfx", .version = "0.1.0" })) == null);
    try std.testing.expect((try backendMinimumViolation(.{ .name = "bgfx", .repo = bgfx, .version = "local:../labelle-bgfx" })) == null);

    try std.testing.expect((try engineMinimumViolation("6.0.0")) == null);
    try std.testing.expect((try engineMinimumViolation("local:../labelle-engine")) == null);
    const e = (try engineMinimumViolation("5.9.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("6.0.0", e.floor);
    try std.testing.expect(std.mem.indexOf(u8, e.describe(&buf), "labelle-engine 5.9.0 is below the minimum supported release 6.0.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, e.describe(&buf), "pin .engine_version 6.0.0 or newer") != null);

    // Every builtin provider default and the bundled engine clear their
    // minimums, so `init` and a bare project never trip them.
    for (std.enums.values(config.Backend)) |be| {
        const bp = config.ProjectConfig.builtinProvider(be) orelse continue;
        try std.testing.expect((try backendMinimumViolation(bp)) == null);
    }
    try std.testing.expect((try engineMinimumViolation(config.ENGINE_VERSION)) == null);

    // Both are compile breaks in the verdict.
    const cfg: config.ProjectConfig = .{
        .name = "p",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = bgfx, .version = "0.51.0" },
        .core_version = config.CORE_VERSION,
        .engine_version = "5.0.0",
        .gfx_version = config.GFX_VERSION,
    };
    const v = try verdict(cfg);
    try std.testing.expect(v.minimum_backend != null);
    try std.testing.expect(v.minimum_engine != null);
    try std.testing.expect(v.refused());
    try std.testing.expect(v.underPolicy(.warn).refused());
    // `upgrade core/engine/gfx` cannot move the backend pin: it only warns
    // about the backend minimum, but the engine minimum still refuses.
    var engine_ok = cfg;
    engine_ok.engine_version = config.ENGINE_VERSION;
    const v2 = try verdict(engine_ok);
    try std.testing.expect(v2.minimum_engine == null);
    try std.testing.expect(v2.refused());
    try std.testing.expect(!v2.underPolicy(.warn).refused());
    try std.testing.expect(v2.underPolicy(.refuse).refused());
}

// ── core ⇄ engine ⇄ gfx trio floor validation ─────────────────────────
//
// PRODUCTION check (#733 review, round 3 — the same shape #736's Major had):
// the trio floors used to live only in a test helper, so
// `labelle-assembler init game --engine-version=2.12.2` combined that explicit
// pin with the core/gfx 2.0.0 defaults, passed the backend/core-only validator
// above, and wrote the exact combination the test declared incompatible. The
// table below is the ONE place the trio floors live; `checkTrioFloors` (the
// test helper) wraps this same function. Scope: `init` only — generate/upgrade
// is labelle-assembler#739's.

const TrioPackage = enum {
    core,
    engine,
    gfx,

    fn label(self: TrioPackage) []const u8 {
        return switch (self) {
            .core => "labelle-core",
            .engine => "labelle-engine",
            .gfx => "labelle-gfx",
        };
    }
    fn flag(self: TrioPackage) []const u8 {
        return switch (self) {
            .core => "--core-version",
            .engine => "--engine-version",
            .gfx => "--gfx-version",
        };
    }
    fn curatedDefault(self: TrioPackage) []const u8 {
        return switch (self) {
            .core => config.CORE_VERSION,
            .engine => config.ENGINE_VERSION,
            .gfx => config.GFX_VERSION,
        };
    }
};

/// One floor: `subject >= subject_at_least` puts `requires >= floor` on the
/// project.
const TrioFloor = struct {
    subject: TrioPackage,
    subject_at_least: []const u8,
    requires: TrioPackage,
    floor: []const u8,
    severity: FloorSeverity,
    /// Why, in the words the diagnostic prints.
    why: []const u8,
};

/// Strictest (newest line) first, so the reported violation is the
/// actionable one. The 2.0.0 line (PR #733, game-owned shader materials):
/// gfx 2.0.0 dispatches generic material draws through core 2.0.0's
/// `shader_material` contract (its build.zig.zon pins core 2.0.0), and
/// engine 3.0.0's entity material API is built on gfx 2.0.0 (its
/// build.zig.zon pins gfx 2.0.0). The 1.x core carried the specialized
/// PixelWater contract these replaced, and engine <= 2.12.x still compiles
/// its PixelWater simulation against it — so nothing below the 2.0.0 line
/// mixes with anything on it, in either direction.
///
/// #679: gfx >= 1.30.0 re-exports `core.TextureId` rather than declaring its
/// own (labelle-gfx#328). That type landed in core 1.28.0, and the assembler
/// unifies every package onto the project's `core_version` — so gfx 1.30.x
/// against core < 1.28.0 dies inside the dependency with "root source file
/// struct 'root' has no member named 'TextureId'". Engine >= 2.12.1 is the
/// matching half (`game.nativeTextureId` compiles against the typed gfx
/// surface, labelle-engine#813 phase 4) — CURATED, the engine takes no
/// direct gfx dependency.
///
/// engine >= 2.11.0 floors core >= 1.27.0: core's `ChildrenComponent` went
/// ArrayList-backed and `addChild` takes an allocator (labelle-core#65/#66),
/// and the engine takes a REAL module dependency on core — an older core
/// fails to compile.
///
/// engine >= 2.11.0 also floors gfx >= 1.28.0, but that one is a CURATED
/// floor, not a compile break: the engine module takes no direct gfx
/// dependency (the renderer arrives via `RenderImpl`), and its post-fx
/// passthrough is `@hasDecl`-gated — labelle-engine `src/game/post_fx_mixin.zig`
/// says in so many words that "an older gfx (< v1.28.0) … compiles to a
/// no-op". So the pairing BUILDS; it just silently drops the post-fx stack
/// the engine advertises. A curated set is what `labelle init` stamps and
/// `upgrade all` writes, so it must be the coherent set, not merely one
/// that compiles — hence the assertion, with the distinction recorded here
/// so nobody later "fixes" a legitimate compile failure by relaxing it.
///
/// gfx >= 4.0.0 floors engine >= 8.0.0 — COMPILE BREAK (labelle-gfx#328
/// P4, labelle-engine#983): gfx 4.0.0's `drawMesh` / `drawScreenTexture`
/// seams take core's typed `TextureId`, and engine 7.x passes a bare `u32`
/// (verified: engine 7.0.0 + gfx 4.0.0 fails in `mesh_mixin` and
/// `ui_kit_mixin`). The reverse pairing, engine 8.0.0 on gfx 3.x, builds:
/// the engine normalizes onto a `u32` seam.
///
/// core >= 4.0.0 floors engine >= 7.0.0 — CURATED (labelle-core#90,
/// labelle-engine#958): core 4.0.0 deletes the gamepad contract and the
/// `android_backend` seam, and engine 7.0.0 is the release built without
/// them. Engine 6.x still compiles on core 4.0.0 as long as the game calls
/// none of its gamepad API (its gamepad paths are comptime-gated and lazily
/// analyzed; verified by building engine 6.3.0's suite against core 4.0.0:
/// only the gamepad tests fail), so it is not a compile break.
const trio_floors = [_]TrioFloor{
    .{ .subject = .gfx, .subject_at_least = "4.0.0", .requires = .engine, .floor = "8.0.0", .severity = .compile_break, .why = "gfx 4.0.0's renderer seams (`drawMesh`, `drawScreenTexture`) take core's typed `TextureId`; an engine below 8.0.0 still passes a bare `u32` and fails to compile" },
    .{ .subject = .core, .subject_at_least = "4.0.0", .requires = .engine, .floor = "7.0.0", .severity = .curated, .why = "core 4.0.0 drops the gamepad contract; engine 7.0.0 is the release built without it, and an older engine breaks as soon as the game calls its gamepad API" },
    .{ .subject = .engine, .subject_at_least = "4.1.0", .requires = .core, .floor = "2.2.0", .severity = .compile_break, .why = "engine 4.1.0 uses core CursorControls, which only core >= 2.2.0 declares" },
    .{ .subject = .gfx, .subject_at_least = "2.0.0", .requires = .core, .floor = "2.0.0", .severity = .compile_break, .why = "gfx 2.x dispatches material draws through core's `shader_material` contract, which only core >= 2.0.0 declares" },
    .{ .subject = .gfx, .subject_at_least = "2.0.0", .requires = .engine, .floor = "3.0.0", .severity = .compile_break, .why = "an engine below 3.0.0 still compiles the PixelWater simulation the 2.0.0 line removed from core and gfx" },
    .{ .subject = .engine, .subject_at_least = "3.0.0", .requires = .core, .floor = "2.0.0", .severity = .compile_break, .why = "engine 3.x's entity material API is built on core 2.0.0's `shader_material` contract" },
    .{ .subject = .engine, .subject_at_least = "3.0.0", .requires = .gfx, .floor = "2.0.0", .severity = .compile_break, .why = "engine 3.x is built against gfx 2.0.0's generic material draw (its build.zig.zon pins it)" },
    // The REVERSE direction of the same 2.0.0 line (#742): the four rules
    // above trigger only on a NEW gfx or engine, so a project that pins the
    // new CORE against the old engine/gfx — `init --engine-version=2.12.2
    // --gfx-version=1.30.1` over the default core 2.0.0, the pairing that
    // needs BOTH explicit overrides to reach — passed every rule and got
    // scaffolded. Same facts, stated from core's side: engine <= 2.12.x
    // still compiles the PixelWater simulation core 2.0.0 removed, and gfx
    // <= 1.x dispatches through that removed contract. Ordered AFTER the
    // gfx/engine-subject rules so an old core under a NEW gfx keeps naming
    // gfx as the subject (the pin the user just moved).
    .{ .subject = .core, .subject_at_least = "2.0.0", .requires = .engine, .floor = "3.0.0", .severity = .compile_break, .why = "core 2.0.0 removed the PixelWater contract an engine below 3.0.0 still compiles against" },
    .{ .subject = .core, .subject_at_least = "2.0.0", .requires = .gfx, .floor = "2.0.0", .severity = .compile_break, .why = "core 2.0.0 replaced the specialized PixelWater contract with `shader_material`, which only gfx >= 2.0.0 dispatches through" },
    .{ .subject = .gfx, .subject_at_least = "1.30.0", .requires = .core, .floor = "1.28.0", .severity = .compile_break, .why = "gfx >= 1.30.0 re-exports `core.TextureId`, which landed in core 1.28.0 — an older core fails to compile" },
    .{ .subject = .gfx, .subject_at_least = "1.30.0", .requires = .engine, .floor = "2.12.1", .severity = .curated, .why = "engine 2.12.1 is the half released against gfx's typed TextureId surface" },
    .{ .subject = .engine, .subject_at_least = "2.11.0", .requires = .core, .floor = "1.27.0", .severity = .compile_break, .why = "engine >= 2.11.0 takes core's allocator-taking `ChildrenComponent` — an older core fails to compile" },
    .{ .subject = .engine, .subject_at_least = "2.11.0", .requires = .gfx, .floor = "1.28.0", .severity = .curated, .why = "the engine's post-fx passthrough compiles to a no-op on an older gfx, silently dropping the post-fx stack" },
};

/// A trio pin set that violates a floor, with everything the diagnostic names.
pub const TrioViolation = struct {
    core_version: []const u8,
    engine_version: []const u8,
    gfx_version: []const u8,
    floor: TrioFloor,

    fn pinOf(self: TrioViolation, pkg: TrioPackage) []const u8 {
        return switch (pkg) {
            .core => self.core_version,
            .engine => self.engine_version,
            .gfx => self.gfx_version,
        };
    }

    /// What to pass instead: the curated default of the required package
    /// when it satisfies the floor (it always does for the shipped table),
    /// else the floor itself.
    pub fn recommended(self: TrioViolation) []const u8 {
        const def = self.floor.requires.curatedDefault();
        const ok = config.isSemverVersion(def) and (config.pinAtLeast(def, self.floor.floor) catch false);
        return if (ok) def else self.floor.floor;
    }

    pub fn severity(self: TrioViolation) FloorSeverity {
        return self.floor.severity;
    }

    /// The diagnostic, rendered into `buf`: names the subject pin, the
    /// required package and floor, all three pins as given, why, and the
    /// flag to pass.
    pub fn describe(self: TrioViolation, buf: []u8) []const u8 {
        const verb: []const u8 = switch (self.floor.severity) {
            .compile_break => "requires",
            .curated => "is released against",
        };
        return std.mem.print(
            buf,
            "{s} {s} {s} {s} >= {s}; got core {s} / engine {s} / gfx {s} ({s}). Pass {s}={s} (the curated set is core {s} / engine {s} / gfx {s}).",
            .{
                self.floor.subject.label(),  self.pinOf(self.floor.subject), verb,
                self.floor.requires.label(), self.floor.floor,               self.core_version,
                self.engine_version,         self.gfx_version,               self.floor.why,
                self.floor.requires.flag(),  self.recommended(),             config.CORE_VERSION,
                config.ENGINE_VERSION,       config.GFX_VERSION,
            },
        ) catch "core/engine/gfx version floor violated (diagnostic too long to render)";
    }
};

/// The floor the three pins violate, or null when the trio is coherent. A
/// compile break beats a curated floor; among equals the first (strictest)
/// wins.
///
/// A pin that is not a version (`local:…`, a branch name; `isTagVersion`)
/// is resolved elsewhere and cannot be compared, so the rules that READ it are
/// skipped — but ONLY those (#746 review). A blanket early return on any
/// unparseable pin suppressed every rule in the table, including rules whose
/// subject and requirement are both known releases: `core_version =
/// "local:../core"` with engine 3.0.0 / gfx 1.30.1 sailed through `generate`,
/// `check` and `upgrade` even though the table independently states that
/// engine 3.x requires gfx >= 2.0.0, a pairing that cannot compile whatever
/// the local core turns out to be. Each rule reads exactly two pins — its
/// subject and its requirement — so decidability is per rule, not per trio.
pub fn trioFloorViolation(core_version: []const u8, engine_version: []const u8, gfx_version: []const u8) error{UnparsableVersionPin}!?TrioViolation {
    var worst: ?TrioViolation = null;
    for (trio_floors) |f| {
        const v: TrioViolation = .{ .core_version = core_version, .engine_version = engine_version, .gfx_version = gfx_version, .floor = f };
        // This rule's own two pins. A rule is decidable iff BOTH are
        // release-shaped; the third pin is only ever quoted in the
        // diagnostic and never compared.
        if (!config.isTagVersion(v.pinOf(f.subject))) continue;
        if (!config.isTagVersion(v.pinOf(f.requires))) continue;
        if (!try pinAtLeast(v.pinOf(f.subject), f.subject_at_least)) continue;
        if (try pinAtLeast(v.pinOf(f.requires), f.floor)) continue;
        if (worst == null or (f.severity == .compile_break and worst.?.floor.severity != .compile_break)) worst = v;
    }
    return worst;
}

test "a non-release pin suppresses only the rules that READ it — #746 review" {
    // engine 3.x requires gfx >= 2.0.0. That rule's subject (engine) and
    // requirement (gfx) are both known releases, so a `local:` CORE — a pin
    // neither side of the rule reads — must not hide it.
    const local_core = (try trioFloorViolation("local:../labelle-core", "3.0.0", "1.30.1")) orelse
        return error.TestUnexpectedResult;
    // Assert WHICH rule fired, not merely that something did: the value
    // alone would also appear if some unrelated rule had matched.
    try std.testing.expectEqual(TrioPackage.engine, local_core.floor.subject);
    try std.testing.expectEqual(TrioPackage.gfx, local_core.floor.requires);
    try std.testing.expectEqual(FloorSeverity.compile_break, local_core.severity());
    // The unparseable pin is still quoted verbatim in the diagnostic.
    var buf: [1024]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, local_core.describe(&buf), "local:../labelle-core") != null);

    // Symmetrically, a `local:` GFX leaves the core-2.x/engine-3.x rule
    // decidable.
    const local_gfx = (try trioFloorViolation("2.0.0", "2.12.2", "local:../labelle-gfx")) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(TrioPackage.core, local_gfx.floor.subject);
    try std.testing.expectEqual(TrioPackage.engine, local_gfx.floor.requires);

    // A rule is skipped when it is genuinely undecidable: with BOTH the
    // subject and the requirement of every applicable rule unparseable there
    // is nothing to judge.
    try std.testing.expect((try trioFloorViolation("local:../c", "local:../e", "local:../g")) == null);
    // ...and a `local:` pin must not INVENT a violation where the decidable
    // rules are all satisfied.
    try std.testing.expect((try trioFloorViolation("local:../labelle-core", "3.0.0", "2.0.0")) == null);
    try std.testing.expect((try trioFloorViolation("2.0.0", "3.0.0", "local:../labelle-gfx")) == null);
}

test "the 2.x core line floors an OLD engine/gfx pinned under it — #742" {
    var buf: [1024]u8 = undefined;
    // The exact command that survived the front-door proof: BOTH overrides
    // explicit, the core left at its 2.0.0 default. Every pre-#742 rule
    // keyed off a NEW gfx or engine, so this scaffolded clean.
    // (The core default has since moved to 2.1.0; the 2.0.0 literal keeps
    // the exact pre-#742 command.)
    const v = (try trioFloorViolation("2.0.0", "2.12.2", "1.30.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity());
    try std.testing.expectEqual(TrioPackage.core, v.floor.subject);
    try std.testing.expectEqual(TrioPackage.engine, v.floor.requires);
    const msg = v.describe(&buf);
    // Names all three pins, the floor, and the flag to pass. The flag VALUE
    // is `recommended()` — the curated default, which moves with releases —
    // so it is asserted from `config.*_VERSION`, not a literal; the FLOOR
    // is the literal `>= 3.0.0` above.
    try std.testing.expect(std.mem.startsWith(u8, msg, "labelle-core 2.0.0 requires labelle-engine >= 3.0.0; got core 2.0.0 / engine 2.12.2 / gfx 1.30.1 ("));
    try std.testing.expect(std.mem.indexOf(u8, msg, "PixelWater") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "Pass --engine-version=" ++ config.ENGINE_VERSION) != null);

    // The gfx half of the same reverse direction, reported when the engine
    // is already on the 3.x line.
    const g = (try trioFloorViolation("2.0.0", "3.0.0", "1.30.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, g.severity());
    try std.testing.expect(std.mem.indexOf(u8, g.describe(&buf), "Pass --gfx-version=" ++ config.GFX_VERSION) != null);
    // ...and with BOTH old, core is still the subject and the engine floor
    // is named first (the table order the older rules rely on).
    const both = (try trioFloorViolation("2.0.0", "2.6.0", "1.28.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(TrioPackage.core, both.floor.subject);

    // Mechanism check: an OLD core under a NEW gfx still names GFX as the
    // subject — the new rules must not steal the diagnostic from the rule
    // that describes the pin the user moved.
    const old_core = (try trioFloorViolation("1.32.0", "3.0.0", "2.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(TrioPackage.gfx, old_core.floor.subject);

    // Still accepted: the curated 2.0.0 set, and every coherent 1.x set —
    // the new rules key off core >= 2.0.0 and must not touch the 1.x line.
    try std.testing.expect((try trioFloorViolation("2.0.0", "3.0.0", "2.0.0")) == null);
    try std.testing.expect((try trioFloorViolation("1.32.0", "2.12.2", "1.30.1")) == null);
    try std.testing.expect((try trioFloorViolation("1.24.0", "2.7.0", "1.27.0")) == null);
    // A non-release CORE pin leaves the rules whose subject is core
    // unjudged — but no longer the whole table (#746 review): engine 2.12.2
    // / gfx 1.30.1 is a coherent 1.x-era pair, so nothing else fires here
    // and the result is still null, for the RIGHT reason.
    try std.testing.expect((try trioFloorViolation("local:../labelle-core", "2.12.2", "1.30.1")) == null);
    // The same local core with an engine/gfx pair the table DOES reject is
    // now caught; see the dedicated test below.
}

// ── the resolved-config gate (#739): generate / check / upgrade ──────
//
// `init` validates the FLAGS. Everything below validates a CONFIG — the
// same two tables, applied where the pins are already written down.

/// Which OFFICIAL backend `bp` is, identified from the RESOLVED PACKAGE
/// alone — or null for a third-party provider.
///
/// Deliberately does NOT consult `cfg.backend` (#746 review, P1). When a
/// project selects a backend purely through `.backend_package`, the
/// `.backend` enum is IGNORED: any tag beside the package means nothing
/// (see `ProjectConfig.isEnumTagBacked`). Asking "is this package the
/// official provider for `cfg.backend`?" therefore compared an explicit
/// bgfx package against another backend's remote, answered "not official", and
/// silently dropped the bgfx/core floor for exactly the configs that most
/// need it: `.backend_package = .{ .repo = "github.com/labelle-toolkit/
/// labelle-bgfx", .version = "0.21.0" }` with `core_version = "1.32.0"`
/// sailed through `generate`, `check` and `upgrade` and then failed to
/// compile inside the backend.
///
/// The floors are facts about the official release train only: a
/// third-party bgfx-shaped provider carries its own semver, so comparing
/// e.g. acme/bgfx 0.1.0 against 0.21.0 would reject a perfectly good
/// provider as an obsolete labelle-bgfx (same reasoning as
/// `material_pipeline`'s `isOfficialBgfx`). Compared through
/// `config.sameRemote`, so every spelling of the official remote the fetch
/// path accepts is judged (#742).
pub fn officialBackendOf(bp: config.PluginDep) ?config.Backend {
    for (std.enums.values(config.Backend)) |b| {
        const official = config.ProjectConfig.builtinProvider(b) orelse continue;
        if (config.sameRemote(bp.repo, official.repo)) return b;
    }
    return null;
}

/// Is `bp` an official provider package at all?
pub fn isOfficialProvider(bp: config.PluginDep) bool {
    return officialBackendOf(bp) != null;
}

/// The backend/core floor the project's RESOLVED backend package puts on
/// its `.core_version`, or null when the pairing is fine.
///
/// This is the seam `init` cannot reach: `effectiveBackendPackage()` is an
/// explicit `.backend_package` when there is one, else the builtin provider
/// the `.backend` enum tag is shorthand for — and `init` has no
/// `--backend-package` flag, so an explicit package is only ever seen here
/// (#739). A non-official provider and a pin that is not a version
/// (`local:`, a branch) are left alone; a pre-release/build-suffixed pin is
/// judged as its `MAJOR.MINOR.PATCH` (`config.parsePin`, #783).
///
/// The floor TABLE is chosen by the backend the PACKAGE identifies, never
/// by `cfg.backend` — see `officialBackendOf`.
pub fn configBackendCoreFloorViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?FloorViolation {
    return configBackendCoreFloorViolationWith(cfg, null);
}

/// `configBackendCoreFloorViolation`, judged by the backend's own `.requires`
/// when it declares one. That covers what a table of official releases
/// cannot: a third-party provider, and a `local:` checkout.
pub fn configBackendCoreFloorViolationWith(cfg: config.ProjectConfig, requires: ?Requires) error{UnparsableVersionPin}!?FloorViolation {
    if (requires) |r| {
        const bp = cfg.effectiveBackendPackage() orelse return null;
        if (!config.isTagVersion(cfg.core_version)) return null;
        const own = [_]struct { FloorSeverity, ?Requires.Floor }{
            .{ .compile_break, r.core },
            .{ .curated, r.core_recommended },
        };
        for (own) |entry| {
            const severity, const opt = entry;
            const f = opt orelse continue;
            if (try pinAtLeast(cfg.core_version, f.at_least)) continue;
            return .{
                .backend = bp.name,
                .backend_version = shownVersion(bp),
                .core_version = cfg.core_version,
                .core_floor = f.at_least,
                .recommended_core = try strictestCore(r) orelse f.at_least,
                .severity = severity,
                .why = shortWhy(f.why),
            };
        }
        return null;
    }
    const bp = cfg.effectiveBackendPackage() orelse return null;
    const backend = officialBackendOf(bp) orelse return null;
    if (!config.isTagVersion(bp.version)) return null;
    return providerCoreFloorViolation(backend, bp.version, cfg.core_version);
}

/// The higher of a manifest's two core floors: what to pin instead.
fn strictestCore(r: Requires) error{UnparsableVersionPin}!?[]const u8 {
    const hard = (r.core orelse return if (r.core_recommended) |c| c.at_least else null).at_least;
    const soft = (r.core_recommended orelse return hard).at_least;
    return if (try pinAtLeast(soft, hard)) soft else hard;
}

/// A manifest's `.why`, short enough for the diagnostics' fixed buffers: a
/// backend can write any length, and one that overflows would replace the
/// whole message, floor and pin included.
fn shortWhy(why: []const u8) []const u8 {
    if (why.len == 0) return "declared by the backend";
    const max = 240;
    if (why.len <= max) return why;
    var end: usize = max;
    // Not in the middle of a UTF-8 sequence.
    while (end > 0 and why[end] & 0xC0 == 0x80) end -= 1;
    return why[0..end];
}

test "a floor without .why still reads well (#1052 review)" {
    const cfg: config.ProjectConfig = .{ .name = "g", .backend_package = .{ .name = "acme", .repo = "github.com/acme/render", .version = "1.0.0" }, .core_version = "3.0.0" };
    const v = (try configBackendCoreFloorViolationWith(cfg, .{ .core = .{ .at_least = "3.2.0" } })).?;
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, v.describe(&buf), "got 3.0.0 (declared by the backend)") != null);
}

test "a very long .why is cut, not the whole diagnostic (#1052 review)" {
    const long: [2000]u8 = @splat('x');
    const cfg: config.ProjectConfig = .{ .name = "g", .backend_package = .{ .name = "acme", .repo = "github.com/acme/render", .version = "1.0.0" }, .core_version = "3.0.0" };
    const v = (try configBackendCoreFloorViolationWith(cfg, .{ .core = .{ .at_least = "3.2.0", .why = &long } })).?;
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, v.describe(&buf), "acme 1.0.0 requires labelle-core >= 3.2.0; got 3.0.0") != null);
    const accented = "é" ++ @as([239]u8, @splat('a')) ++ "é";
    try std.testing.expect(std.unicode.utf8ValidateSlice(shortWhy("a" ++ accented)));
}

/// The backend version a diagnostic names; a `local:` package has none.
fn shownVersion(bp: config.PluginDep) []const u8 {
    if (bp.isLocal()) return "(local)";
    return if (bp.version.len == 0) "(unpinned)" else bp.version;
}

test "a manifest's .requires replaces the core table, in both directions (#1052)" {
    var cfg: config.ProjectConfig = .{
        .name = "g",
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.61.0" },
        .core_version = "3.1.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
    };
    // The table refuses core 3.1.0 for this release...
    try std.testing.expectEqualStrings("3.2.0", (try configBackendCoreFloorViolation(cfg)).?.core_floor);
    // ...a manifest that allows it wins...
    try std.testing.expect((try configBackendCoreFloorViolationWith(cfg, .{ .core = .{ .at_least = "3.0.0", .why = "w" } })) == null);
    // ...and so does one that asks for more than the table.
    cfg.core_version = "4.0.0";
    try std.testing.expect((try configBackendCoreFloorViolation(cfg)) == null);
    const own: Requires = .{ .core = .{ .at_least = "4.1.0", .why = "needs X" }, .core_recommended = .{ .at_least = "4.2.0", .why = "misses Y" } };
    const hard = (try configBackendCoreFloorViolationWith(cfg, own)).?;
    try std.testing.expectEqual(FloorSeverity.compile_break, hard.severity);
    try std.testing.expectEqualStrings("4.1.0", hard.core_floor);
    try std.testing.expectEqualStrings("4.2.0", hard.recommended_core);
    try std.testing.expect((try verdictWith(cfg, own)).refused());
    // Between the two: a warning only.
    cfg.core_version = "4.1.0";
    const soft = (try configBackendCoreFloorViolationWith(cfg, own)).?;
    try std.testing.expectEqual(FloorSeverity.curated, soft.severity);
    try std.testing.expectEqualStrings("misses Y", soft.why);
    // A non-release core pin is not judged.
    cfg.core_version = "local:../labelle-core";
    try std.testing.expect((try configBackendCoreFloorViolationWith(cfg, own)) == null);
}

test "a manifest's .requires replaces the Android table, for Android projects only (#1052)" {
    var cfg: config.ProjectConfig = .{
        .name = "g",
        .backend_package = .{ .name = "acme", .repo = "github.com/acme/render", .version = "1.0.0" },
        .core_version = config.CORE_VERSION,
        .assembler_version = "0.150.0",
        .plugins = &.{.{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" }},
    };
    const own: Requires = .{ .android = .{
        .provider = .{ .at_least = "0.11.0", .why = "p" },
        .assembler = .{ .at_least = "0.151.0", .why = "needs Z" },
    } };
    const v = (try configPlatformFloorViolationWith(cfg, own)).?;
    try std.testing.expectEqual(PlatformRequirement.assembler, v.requires);
    try std.testing.expect(v.backend_at_least == null);
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, v.describe(&buf), "acme 1.0.0 requires labelle-assembler >= 0.151.0; got 0.150.0 (needs Z)") != null);
    // The third-party provider is unknown to the table.
    try std.testing.expect((try configPlatformFloorViolation(cfg)) == null);
    // Desktop only: not judged.
    cfg.plugins = &.{};
    try std.testing.expect((try configPlatformFloorViolationWith(cfg, own)) == null);
}

test "an explicit bgfx `.backend_package` is floored even though `.backend` is the ignored default — #746 review" {
    // The config `ProjectConfig` documents as ignoring `.backend`: the
    // provider is named ONLY by `.backend_package`, so a `.backend` tag
    // beside it means nothing.
    const cfg: config.ProjectConfig = .{
        .name = "p",
        .backend = .sdl, // ignored — the package selects the backend
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.21.0" },
        .core_version = "1.32.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
    };

    // Assert the MECHANISM, not just the value: the package must identify
    // BGFX, not the `.sdl` tag beside it.
    try std.testing.expectEqual(config.Backend.bgfx, officialBackendOf(cfg.backend_package.?).?);

    // 0.21.0 hard-floors core >= 2.0.0, so this pairing must be refused.
    const v = (try configBackendCoreFloorViolation(cfg)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity);
    try std.testing.expectEqualStrings("bgfx", v.backend);
    try std.testing.expectEqualStrings("0.21.0", v.backend_version);

    // The old code path: `isOfficialProvider(cfg.backend, bp)` compared the
    // bgfx package against the tag's (here SDL's) remote and returned false,
    // so the floor was skipped entirely. Pin that the two remotes really do
    // differ, so this test cannot pass for the wrong reason.
    const sdl_official = config.ProjectConfig.builtinProvider(.sdl).?;
    try std.testing.expect(!config.sameRemote(cfg.backend_package.?.repo, sdl_official.repo));

    // A genuine third-party provider is still left alone, whatever its pin.
    const third_party: config.ProjectConfig = .{
        .name = "p",
        .backend = .bgfx,
        .backend_package = .{ .name = "acme_bgfx", .repo = "github.com/acme/bgfx", .version = "0.1.0" },
        .core_version = "1.32.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
    };
    try std.testing.expect(officialBackendOf(third_party.backend_package.?) == null);
    try std.testing.expect((try configBackendCoreFloorViolation(third_party)) == null);
}

pub const EnforceError = error{ VersionFloorViolation, UnparsableVersionPin };

/// What the two tables say about a config, with no side effects: the
/// violations found (if any) and whether the project must be REFUSED.
///
/// Split out from `enforce` so the policy is testable without emitting
/// `std.log.err` — and so a test asserts WHICH path ran (backend table vs
/// trio table, refuse vs warn), not merely that something happened.
pub const Verdict = struct {
    backend: ?FloorViolation = null,
    trio: ?TrioViolation = null,
    /// Backend ⇄ provider/assembler (labelle-bgfx#303). Always a compile break.
    platform: ?PlatformViolation = null,
    /// Core ⇄ backend (labelle-core#90). Always a compile break.
    core_backend: ?CoreBackendViolation = null,
    /// Backend provider below its minimum supported release (#986).
    /// Always a compile break.
    minimum_backend: ?MinimumViolation = null,
    /// Engine below its minimum supported release (#986). Always a
    /// compile break.
    minimum_engine: ?MinimumViolation = null,

    /// A compile break on any table: the pairing cannot build.
    pub fn refused(self: Verdict) bool {
        if (self.backend) |v| if (v.severity == .compile_break) return true;
        if (self.trio) |v| if (v.severity() == .compile_break) return true;
        if (self.platform != null) return true;
        if (self.core_backend != null) return true;
        if (self.minimum_backend != null) return true;
        if (self.minimum_engine != null) return true;
        return false;
    }

    /// The verdict a caller with `policy` refuses on: under `.warn`
    /// (`upgrade core/engine/gfx`, which cannot move a provider or
    /// assembler pin) the platform table and the backend minimum only warn.
    pub fn underPolicy(self: Verdict, policy: PlatformPolicy) Verdict {
        var v = self;
        if (policy == .warn) {
            v.platform = null;
            v.minimum_backend = null;
        }
        return v;
    }

    /// A curated floor tripped with no compile break: it builds, but it is
    /// not the pairing the backend/trio was released as.
    pub fn warned(self: Verdict) bool {
        return !self.refused() and (self.backend != null or self.trio != null);
    }
};

/// Run every table over a config.
pub fn verdict(cfg: config.ProjectConfig) error{UnparsableVersionPin}!Verdict {
    return verdictWith(cfg, null);
}

/// `verdict`, with the backend's own `.requires` in place of the per-backend
/// core and platform tables.
pub fn verdictWith(cfg: config.ProjectConfig, requires: ?Requires) error{UnparsableVersionPin}!Verdict {
    return .{
        .backend = try configBackendCoreFloorViolationWith(cfg, requires),
        .trio = try trioFloorViolation(cfg.core_version, cfg.engine_version, cfg.gfx_version),
        .platform = try configPlatformFloorViolationWith(cfg, requires),
        .core_backend = try configCoreBackendFloorViolation(cfg),
        .minimum_backend = try configBackendMinimumViolation(cfg),
        .minimum_engine = try engineMinimumViolation(cfg.engine_version),
    };
}

/// `verdict` plus the #736 severity policy: a compile break is refused with
/// `error.VersionFloorViolation`, a curated floor logs a warning and
/// proceeds. `ctx` prefixes the diagnostic with the command that is
/// speaking (`"labelle-assembler generate"`).
///
/// Used by `generate`, `check` and `upgrade`. `upgrade` calls it on the
/// PROSPECTIVE config — the pins as they would be written — so the refusal
/// happens before `project.labelle` is rewritten, not after.
pub fn enforce(cfg: config.ProjectConfig, ctx: []const u8, requires: ?Requires) EnforceError!void {
    return enforceWith(cfg, ctx, .refuse, requires);
}

/// What `enforceWith` does with a platform violation.
pub const PlatformPolicy = enum { refuse, warn };

/// `enforce`, with the platform table's policy chosen by the caller:
/// `upgrade core/engine/gfx` cannot move a provider or assembler pin, so a
/// platform violation already in the file only warns there.
pub fn enforceWith(cfg: config.ProjectConfig, ctx: []const u8, platform_policy: PlatformPolicy, requires: ?Requires) EnforceError!void {
    const v = try verdictWith(cfg, requires);
    // Both diagnostics are printed before refusing: a hand-edited project
    // that broke both pairings should learn both in one run.
    if (v.backend) |b| {
        var buf: [512]u8 = undefined;
        switch (b.severity) {
            .compile_break => std.log.err("{s}: {s}", .{ ctx, b.describe(&buf) }),
            .curated => std.log.warn("{s}: {s}", .{ ctx, b.describe(&buf) }),
        }
    }
    if (v.trio) |t| {
        var buf: [1024]u8 = undefined;
        switch (t.severity()) {
            .compile_break => std.log.err("{s}: {s}", .{ ctx, t.describe(&buf) }),
            .curated => std.log.warn("{s}: {s}", .{ ctx, t.describe(&buf) }),
        }
    }
    if (v.platform) |p| {
        var buf: [512]u8 = undefined;
        switch (platform_policy) {
            .refuse => std.log.err("{s}: {s}", .{ ctx, p.describe(&buf) }),
            .warn => std.log.warn("{s}: {s}", .{ ctx, p.describe(&buf) }),
        }
    }
    if (v.core_backend) |c| {
        var buf: [512]u8 = undefined;
        std.log.err("{s}: {s}", .{ ctx, c.describe(&buf) });
    }
    if (v.minimum_backend) |m| {
        var buf: [512]u8 = undefined;
        switch (platform_policy) {
            .refuse => std.log.err("{s}: {s}", .{ ctx, m.describe(&buf) }),
            .warn => std.log.warn("{s}: {s}", .{ ctx, m.describe(&buf) }),
        }
    }
    if (v.minimum_engine) |m| {
        var buf: [512]u8 = undefined;
        std.log.err("{s}: {s}", .{ ctx, m.describe(&buf) });
    }
    if (v.underPolicy(platform_policy).refused()) return error.VersionFloorViolation;
}

test "bgfx >= 0.57.0 floors the android provider at 0.11.0 and the assembler at 0.144.0 — labelle-bgfx#303" {
    const base: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.57.0" },
        .core_version = "3.2.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
        .assembler_version = "0.144.0",
        .plugins = &.{.{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" }},
    };
    // The released set passes.
    try std.testing.expect((try configPlatformFloorViolation(base)) == null);
    try std.testing.expect(!(try verdict(base)).refused());

    // An older provider is refused, and the diagnostic names the fix.
    var old_android = base;
    old_android.plugins = &.{.{ .name = "android", .repo = "https://github.com/labelle-toolkit/labelle-android.git", .version = "0.10.0" }};
    const a = (try configPlatformFloorViolation(old_android)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PlatformRequirement.android_provider, a.requires);
    try std.testing.expectEqualStrings("0.11.0", a.floor);
    try std.testing.expect((try verdict(old_android)).refused());
    var buf: [512]u8 = undefined;
    const msg = a.describe(&buf);
    try std.testing.expect(std.mem.indexOf(u8, msg, "bgfx 0.57.0 requires labelle-android >= 0.11.0; got 0.10.0") != null);

    // An older assembler pin is refused.
    var old_asm = base;
    old_asm.assembler_version = "0.143.0";
    const s = (try configPlatformFloorViolation(old_asm)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PlatformRequirement.assembler, s.requires);
    try std.testing.expectEqualStrings("0.144.0", s.floor);
    try std.testing.expect(std.mem.indexOf(u8, s.describe(&buf), "Set .assembler_version to 0.144.0") != null);

    // A desktop-only project (no android plugin, no `.android` block) is not
    // judged, even on an old assembler (Codex review on #1004)...
    var desktop_old_asm = base;
    desktop_old_asm.plugins = &.{};
    desktop_old_asm.assembler_version = "0.143.0";
    try std.testing.expect(!targetsAndroid(desktop_old_asm));
    try std.testing.expect((try configPlatformFloorViolation(desktop_old_asm)) == null);
    try std.testing.expect(!(try verdict(desktop_old_asm)).refused());
    // ...while an `.android` block alone makes it an Android project.
    var android_block = desktop_old_asm;
    android_block.android = .{};
    try std.testing.expect(targetsAndroid(android_block));
    try std.testing.expectEqual(PlatformRequirement.assembler, (try configPlatformFloorViolation(android_block)).?.requires);

    // `enforceWith(.warn)` (upgrade core/engine/gfx) does not refuse a
    // platform violation already in the file; `enforce` (generate/check)
    // refuses it, because the verdict does.
    try std.testing.expect((try verdict(old_asm)).refused());
    try enforceWith(old_asm, "t", .warn, null);

    // Not judged: bgfx before 0.57.0, no android plugin (a desktop project),
    // a `local:` assembler, and a third-party backend.
    var older_bgfx = old_android;
    older_bgfx.backend_package.?.version = "0.56.0";
    older_bgfx.assembler_version = "0.143.0";
    try std.testing.expect((try configPlatformFloorViolation(older_bgfx)) == null);
    var desktop = base;
    desktop.plugins = &.{};
    try std.testing.expect((try configPlatformFloorViolation(desktop)) == null);
    var local_asm = base;
    local_asm.assembler_version = "local:../labelle-assembler";
    try std.testing.expect((try configPlatformFloorViolation(local_asm)) == null);
    var third_party = old_android;
    third_party.backend_package = .{ .name = "bgfx", .repo = "github.com/acme/bgfx", .version = "1.0.0" };
    try std.testing.expect((try configPlatformFloorViolation(third_party)) == null);
}

test "bgfx >= 0.58.0 floors the assembler at 0.145.0 on Android — labelle-assembler#955" {
    const base: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.58.0" },
        .core_version = "4.0.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
        .assembler_version = "0.145.0",
        .plugins = &.{.{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" }},
    };
    try std.testing.expect((try configPlatformFloorViolation(base)) == null);
    try std.testing.expect(!(try verdict(base)).refused());

    // 0.144.0 satisfies the 0.57.0 rule but not the 0.58.0 one.
    var old_asm = base;
    old_asm.assembler_version = "0.144.0";
    const v = (try configPlatformFloorViolation(old_asm)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PlatformRequirement.assembler, v.requires);
    try std.testing.expectEqualStrings("0.58.0", v.backend_at_least.?);
    try std.testing.expectEqualStrings("0.145.0", v.floor);
    var buf: [512]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, v.describe(&buf), "Set .assembler_version to 0.145.0") != null);

    // bgfx 0.57.0 keeps the 0.144.0 floor; a desktop project is not judged.
    var bgfx57 = old_asm;
    bgfx57.backend_package.?.version = "0.57.0";
    bgfx57.core_version = "3.2.0";
    bgfx57.engine_version = "6.2.2";
    try std.testing.expect((try configPlatformFloorViolation(bgfx57)) == null);
    var desktop = old_asm;
    desktop.plugins = &.{};
    try std.testing.expect((try configPlatformFloorViolation(desktop)) == null);
}

test "core >= 4.0.0 floors bgfx at 0.58.0 on Android — labelle-assembler#955" {
    const base: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.58.0" },
        .core_version = "4.0.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
        .assembler_version = "0.145.0",
        .plugins = &.{.{ .name = "android", .repo = "github.com/labelle-toolkit/labelle-android", .version = "0.11.0" }},
    };
    try std.testing.expect((try configCoreBackendFloorViolation(base)) == null);

    // core 4 with bgfx 0.57.0 on Android: a compile break, refused.
    var old_bgfx = base;
    old_bgfx.backend_package.?.version = "0.57.0";
    const v = (try configCoreBackendFloorViolation(old_bgfx)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0.58.0", v.floor);
    try std.testing.expectEqualStrings("bgfx", v.backend);
    const vd = try verdict(old_bgfx);
    try std.testing.expect(vd.refused());
    try std.testing.expect(vd.core_backend != null and vd.backend == null and vd.platform == null);
    var buf: [512]u8 = undefined;
    const msg = v.describe(&buf);
    try std.testing.expect(std.mem.indexOf(u8, msg, "labelle-core 4.0.0 requires labelle-bgfx >= 0.58.0 on Android; got 0.57.0") != null);

    // An `.android` block alone also makes it an Android project.
    var android_block = old_bgfx;
    android_block.plugins = &.{};
    android_block.android = .{};
    try std.testing.expect((try configCoreBackendFloorViolation(android_block)) != null);

    // Not judged: a desktop project, core below 4.0.0, a `local:` core, a
    // branch backend pin, and a third-party backend.
    var desktop = old_bgfx;
    desktop.plugins = &.{};
    try std.testing.expect((try configCoreBackendFloorViolation(desktop)) == null);
    var core3 = old_bgfx;
    core3.core_version = "3.2.0";
    try std.testing.expect((try configCoreBackendFloorViolation(core3)) == null);
    var local_core = old_bgfx;
    local_core.core_version = "local:../labelle-core";
    try std.testing.expect((try configCoreBackendFloorViolation(local_core)) == null);
    var branch = old_bgfx;
    branch.backend_package.?.version = "main";
    try std.testing.expect((try configCoreBackendFloorViolation(branch)) == null);
    var third_party = old_bgfx;
    third_party.backend_package = .{ .name = "bgfx", .repo = "github.com/acme/bgfx", .version = "0.1.0" };
    try std.testing.expect((try configCoreBackendFloorViolation(third_party)) == null);
}

test "a project with no android plugin or block, generated for android, is judged by both Android floor tables — #1009 review" {
    // What `generate --platform android` / `--target android` hands the
    // floors: project.labelle says nothing about Android, the override
    // landed in `cfg.platform` (main.zig).
    const desktop: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.56.0" },
        .core_version = "4.0.0",
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
        .assembler_version = "0.143.0",
    };
    try std.testing.expect(!targetsAndroid(desktop));
    try std.testing.expect(!(try verdict(desktop)).refused());

    var android = desktop;
    android.platform = .android;
    try std.testing.expect(targetsAndroid(android));
    // core 4.0.0 with bgfx 0.56.0 (labelle-assembler#955).
    const cb = (try verdict(android)).core_backend orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0.58.0", cb.floor);
    try std.testing.expect((try verdict(android)).refused());

    // bgfx 0.57.0 on an old assembler (labelle-bgfx#303).
    var bgfx57 = android;
    bgfx57.backend_package.?.version = "0.57.0";
    bgfx57.core_version = "3.2.0";
    bgfx57.engine_version = "6.2.2";
    const p = (try configPlatformFloorViolation(bgfx57)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(PlatformRequirement.assembler, p.requires);
    try std.testing.expectEqualStrings("0.144.0", p.floor);
    // ...and the same project for desktop or wasm is not judged.
    bgfx57.platform = .wasm;
    try std.testing.expect((try configPlatformFloorViolation(bgfx57)) == null);
}

test "core >= 4.0.0 curates engine >= 7.0.0 — labelle-assembler#955" {
    // The scaffold set is clean.
    try std.testing.expect((try trioFloorViolation("4.0.0", "7.0.0", "3.0.0")) == null);
    // Engine 6 on core 4 builds (no gamepad calls), so it only warns.
    const t = (try trioFloorViolation("4.0.0", "6.3.0", "3.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.curated, t.severity());
    // Engine 7 on core 3.2 is not this floor's business.
    try std.testing.expect((try trioFloorViolation("3.2.0", "6.2.2", "3.0.0")) == null);
}

test "gfx >= 4.0.0 hard-floors engine >= 8.0.0 — labelle-gfx#328 P4" {
    // The new scaffold set is clean.
    try std.testing.expect((try trioFloorViolation("4.0.0", "8.0.0", "4.0.0")) == null);
    // gfx 4 under engine 7 does not compile (typed TextureId seams).
    const t = (try trioFloorViolation("4.0.0", "7.0.0", "4.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, t.severity());
    try std.testing.expectEqualStrings("8.0.0", t.floor.floor);
    // Engine 8 on gfx 3 builds (u32 seam, normalized), so no floor.
    try std.testing.expect((try trioFloorViolation("4.0.0", "8.0.0", "3.2.1")) == null);
    // The previous curated set stays coherent.
    try std.testing.expect((try trioFloorViolation("4.0.0", "7.0.0", "3.0.0")) == null);
}

test "the resolved-config gate judges an explicit .backend_package init can never see — #739" {
    // The curated set: the builtin bgfx provider (0.30.0) hard-floors core
    // >= 2.1.0, so `base` rides the scaffold trio rather than a literal.
    const base: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .core_version = config.CORE_VERSION,
        .engine_version = config.ENGINE_VERSION,
        .gfx_version = config.GFX_VERSION,
    };

    // The BUILTIN provider (no `.backend_package`): the enum-as-shorthand
    // default is the official train, so a hand-edited `.core_version` below
    // its hard floor is refused with the same diagnostic `init` gives.
    var builtin_old_core = base;
    builtin_old_core.core_version = "1.32.0";
    builtin_old_core.engine_version = "2.12.2";
    builtin_old_core.gfx_version = "1.30.1";
    const v = (try configBackendCoreFloorViolation(builtin_old_core)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity);
    // The default bgfx (0.56.0) floors core >= 3.2.0 (`video_frames`), the strictest hard floor.
    try std.testing.expectEqualStrings("3.2.0", v.core_floor);
    try std.testing.expect((try verdict(builtin_old_core)).refused());
    // ...and the trio ITSELF is coherent there, so the refusal comes from
    // the backend table, not the trio one (assert which path ran).
    try std.testing.expect((try trioFloorViolation(builtin_old_core.core_version, builtin_old_core.engine_version, builtin_old_core.gfx_version)) == null);

    // An EXPLICIT `.backend_package` — unreachable from `init`, which has no
    // `--backend-package` flag — is judged too, in every spelling of the
    // official remote (#742).
    inline for (.{
        "github.com/labelle-toolkit/labelle-bgfx",
        "https://github.com/labelle-toolkit/labelle-bgfx.git",
    }) |spelling| {
        var explicit = base;
        explicit.backend_package = .{ .name = "bgfx", .repo = spelling, .version = "0.20.0" };
        explicit.core_version = "1.26.0"; // below bgfx 0.15.0's HARD floor
        explicit.engine_version = "2.6.0";
        explicit.gfx_version = "1.28.1";
        const e = (try configBackendCoreFloorViolation(explicit)) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(FloorSeverity.compile_break, e.severity);
        try std.testing.expectEqualStrings("1.28.0", e.core_floor);
        try std.testing.expect((try verdict(explicit)).refused());
    }

    // A CURATED floor warns and PASSES: bgfx 0.20.0 on core 1.28.0 builds.
    var curated = base;
    curated.backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.20.0" };
    curated.core_version = "1.28.0";
    curated.engine_version = "2.12.2";
    curated.gfx_version = "1.30.1";
    const c = (try configBackendCoreFloorViolation(curated)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.curated, c.severity);
    // Curated = WARN, not refuse, on the backend/core table. (bgfx 0.20.0
    // and engine 2.12.2 are below their minimum supported releases, #986,
    // so the full verdict refuses on that table instead.)
    const cv = try verdict(curated);
    try std.testing.expect(cv.minimum_backend != null and cv.minimum_engine != null);
    try std.testing.expect(!withoutMinimums(cv).refused());
    try std.testing.expect(withoutMinimums(cv).warned());

    // Not this validator's business: a CUSTOM provider (its own semver), a
    // `local:` checkout, a backend with no floors, and a non-release core.
    var custom = base;
    custom.backend_package = .{ .name = "bgfx", .repo = "github.com/acme/bgfx-provider", .version = "0.1.0" };
    try std.testing.expect((try configBackendCoreFloorViolation(custom)) == null);
    var local = base;
    local.backend_package = .{ .name = "bgfx", .repo = "local:../labelle-bgfx", .version = "0.1.0" };
    try std.testing.expect((try configBackendCoreFloorViolation(local)) == null);
    var sdl = base;
    sdl.backend = .sdl;
    sdl.core_version = "1.26.0";
    sdl.engine_version = "2.6.0";
    sdl.gfx_version = "1.28.1";
    try std.testing.expect((try configBackendCoreFloorViolation(sdl)) == null);
    // (engine 2.6.0 is below its minimum supported release, #986.)
    try std.testing.expect(!withoutMinimums(try verdict(sdl)).refused());
    var local_core = base;
    local_core.core_version = "local:../labelle-core";
    try std.testing.expect((try configBackendCoreFloorViolation(local_core)) == null);

    // The curated defaults — what every fresh scaffold and every
    // `upgrade all` writes — pass the gate clean (no warning either), and
    // `enforce` (the logging wrapper the commands call) returns.
    try std.testing.expect(!(try verdict(base)).refused());
    try std.testing.expect(!(try verdict(base)).warned());
    try enforce(base, "t", null);
    try enforce(.{ .name = "g" }, "t", null);
    try std.testing.expect(!(try verdict(.{ .name = "g" })).warned());
}

test "the resolved-config gate refuses an incoherent TRIO on a floorless backend — #739" {
    // The trio half is backend-independent: a `.backend = .null` project
    // (or sdl, or a `local:` backend) still cannot mix the 2.0.0 line
    // with the 1.x line.
    const cfg: config.ProjectConfig = .{
        .name = "g",
        .backend = .null,
        .core_version = "2.0.0",
        .engine_version = "2.12.2",
        .gfx_version = "1.30.1",
    };
    // Assert WHICH table refused: the backend one has nothing to say here.
    try std.testing.expect((try configBackendCoreFloorViolation(cfg)) == null);
    const v = try verdict(cfg);
    try std.testing.expect(v.backend == null);
    try std.testing.expect(v.trio != null);
    try std.testing.expect(v.refused());
}

test "init refuses --engine-version=2.12.2 under the 2.0.0 core/gfx defaults with a named diagnostic; defaults pass — #733 review round 3" {
    var buf: [1024]u8 = undefined;
    // The front-door failure: the explicit engine pin against the curated
    // core/gfx defaults trips a COMPILE-BREAK floor (refused, not warned),
    // and the diagnostic names all three pins, the floor, and the flag.
    // gfx pinned to a literal 4.0.0 (not `config.GFX_VERSION`) so a
    // `-Dgfx_version=` override cannot change which floor is hit first.
    const v = (try trioFloorViolation(config.CORE_VERSION, "2.12.2", "4.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity());
    try std.testing.expectEqual(TrioPackage.engine, v.floor.requires);
    // Under gfx 4.0.0 the FIRST floor hit is the newest one (gfx >= 4.0.0
    // needs engine >= 8.0.0), the most useful to name.
    try std.testing.expectEqualStrings("8.0.0", v.floor.floor);
    const msg = v.describe(&buf);
    try std.testing.expect(std.mem.startsWith(u8, msg, "labelle-gfx 4.0.0 requires labelle-engine >= 8.0.0; got core " ++ config.CORE_VERSION ++ " / engine 2.12.2 / gfx 4.0.0 ("));
    try std.testing.expect(std.mem.indexOf(u8, msg, "TextureId") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "Pass --engine-version=" ++ config.ENGINE_VERSION) != null);

    // The 2.0.0-line floor itself, under a gfx 3.x pin: still the PixelWater one.
    const pw = (try trioFloorViolation(config.CORE_VERSION, "2.12.2", "3.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, pw.severity());
    try std.testing.expectEqualStrings("3.0.0", pw.floor.floor);
    try std.testing.expect(std.mem.indexOf(u8, pw.describe(&buf), "PixelWater") != null);

    // The other direction and the other package: an old gfx or core under
    // the new engine is refused too, naming the right flag.
    const g = (try trioFloorViolation("2.0.0", "3.0.0", "1.30.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, g.severity());
    try std.testing.expect(std.mem.indexOf(u8, g.describe(&buf), "Pass --gfx-version=" ++ config.GFX_VERSION) != null);
    const c = (try trioFloorViolation("1.32.0", "3.0.0", "2.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, c.describe(&buf), "Pass --core-version=" ++ config.CORE_VERSION) != null);

    // A CURATED floor is reported as a warning-shaped violation, and a
    // compile break wins over it when both are tripped.
    const w = (try trioFloorViolation("1.28.0", "2.12.0", "1.30.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.curated, w.severity());
    try std.testing.expect(std.mem.indexOf(u8, w.describe(&buf), "is released against labelle-engine >= 2.12.1") != null);
    const both = (try trioFloorViolation("1.27.0", "2.12.0", "1.30.1")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, both.severity());

    // Accepted: the defaults and every earlier curated set.
    try std.testing.expect((try trioFloorViolation(config.CORE_VERSION, config.ENGINE_VERSION, config.GFX_VERSION)) == null);
    try std.testing.expect((try trioFloorViolation("2.0.0", "3.0.0", "2.0.0")) == null);
    try std.testing.expect((try trioFloorViolation("1.32.0", "2.12.2", "1.30.1")) == null);
    // A non-release CORE pin used to suppress the WHOLE table; now it
    // suppresses only the rules that read core (#746 review). gfx 2.0.0 with
    // engine 2.12.2 is a compile break the table states without reference to
    // core, so it is caught even though the core pin is unresolvable here.
    const local_core_bad_pair = (try trioFloorViolation("local:../labelle-core", "2.12.2", "2.0.0")) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(TrioPackage.gfx, local_core_bad_pair.floor.subject);
    try std.testing.expectEqual(TrioPackage.engine, local_core_bad_pair.floor.requires);
    // ...and the same local core over a COHERENT engine/gfx pair is still
    // accepted, so the rule above is the table firing, not the local pin.
    try std.testing.expect((try trioFloorViolation("local:../labelle-core", "3.0.0", "2.0.0")) == null);
    try std.testing.expectError(error.UnparsableVersionPin, trioFloorViolation("1.2.3.4", "3.0.0", "2.0.0"));
}

/// Test-shaped wrapper over the PRODUCTION trio validator `init` runs
/// (`trioFloorViolation`): a curated set must be COHERENT, so any floor
/// violation — compile break or curated — fails the assertion. The table
/// the tests pin is the table the user hits (#733 review, round 3).
fn checkTrioFloors(core_version: []const u8, engine_version: []const u8, gfx_version: []const u8) !void {
    if (try trioFloorViolation(core_version, engine_version, gfx_version)) |_| return error.TestUnexpectedResult;
}

test "scaffold pins a MUTUALLY COMPATIBLE trio — #679 regression" {
    // The curated core/engine/gfx defaults in `build.zig` are what every
    // fresh `labelle init` stamps, so an incoherent trio fails `labelle
    // build` before the user has written a line of code. The CI
    // `curated-set` job compiles the real thing; this test is the cheap,
    // hermetic half — it encodes the cross-package floors so a one-package
    // bump cannot land green and be caught only on a cold user machine.
    //
    // Read from `config.*_VERSION` (the build options), NOT from a
    // scaffolded file, so `-Dcore_version=` overrides are checked too.
    // See `checkTrioFloors` for what each floor is and why.
    try std.testing.expect(config.isSemverVersion(config.CORE_VERSION));
    try std.testing.expect(config.isSemverVersion(config.ENGINE_VERSION));
    try std.testing.expect(config.isSemverVersion(config.GFX_VERSION));

    try checkTrioFloors(config.CORE_VERSION, config.ENGINE_VERSION, config.GFX_VERSION);
}

test "curated-trio floors reject each incoherent combination — #683 review" {
    // The floors themselves, against synthetic trios: the test above can
    // only ever see whatever `build.zig` defaults to today, so without
    // these a floor could be silently dropped and still go green.
    try checkTrioFloors("2.1.0", "3.4.1", "2.2.0"); // the current curated set (init defaults to bgfx)
    try checkTrioFloors("2.0.0", "3.0.0", "2.0.0"); // the PR #733 curated set — still coherent
    try checkTrioFloors("1.32.0", "2.12.2", "1.30.1"); // the #736 curated set — still coherent
    try checkTrioFloors("1.28.0", "2.12.2", "1.30.1"); // the pre-#731 curated set — still coherent

    // The 2.0.0 line does not mix with the 1.x line in any direction:
    // gfx 2.0.0 needs core 2.0.0 + engine 3.0.0; engine 3.0.0 needs
    // core 2.0.0 + gfx 2.0.0.
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.32.0", "3.0.0", "2.0.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("2.0.0", "2.12.2", "2.0.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("2.0.0", "3.0.0", "1.30.1"));
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.32.0", "3.0.0", "1.30.1"));

    // gfx >= 1.30.0 needs core >= 1.28.0 and engine >= 2.12.1.
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.27.0", "2.12.2", "1.30.1"));
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.28.0", "2.12.0", "1.30.1"));

    // engine >= 2.11.0 needs core >= 1.27.0 and gfx >= 1.28.0. The gfx half
    // is the floor #683 review found missing: this trio used to pass.
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.26.0", "2.11.0", "1.29.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkTrioFloors("1.27.0", "2.11.0", "1.27.0"));

    // Below every floor, nothing is asserted — old coherent sets stay legal.
    try checkTrioFloors("1.24.0", "2.7.0", "1.27.0");
}

/// The builtin backend providers are curated WITH the trio (#731 review):
/// a `labelle init --backend=bgfx` scaffold pairs `src/config.zig`'s bgfx
/// default with the core default above. The floors themselves live in
/// `bgfx_core_floors` (see the rationale there); this helper is a thin
/// test-shaped wrapper over the PRODUCTION validator `init` runs, so the
/// table the tests pin is the table the user hits (#736 review).
fn checkBgfxProviderFloors(core_version: []const u8, bgfx_version: []const u8) !void {
    if (try providerCoreFloorViolation(.bgfx, bgfx_version, core_version)) |_| return error.TestUnexpectedResult;
}

test "scaffold core default pairs with the builtin bgfx provider — #731 review" {
    // Read the REAL default from `builtinProvider`, not a copy of its version
    // string, so a provider bump that forgets the trio fails here.
    const bgfx = config.ProjectConfig.builtinProvider(.bgfx) orelse return error.TestUnexpectedResult;
    try std.testing.expect(config.isSemverVersion(bgfx.version));
    try checkBgfxProviderFloors(config.CORE_VERSION, bgfx.version);
}

test "bgfx-provider floors reject the #731 pairings" {
    try checkBgfxProviderFloors("2.1.0", "0.30.0"); // the curated pairing (init defaults to bgfx)
    try checkBgfxProviderFloors("2.1.0", "0.26.0"); // the first provider on the 2.1.0 floor
    try checkBgfxProviderFloors("2.0.0", "0.25.2"); // the last provider below it — still coherent
    try checkBgfxProviderFloors("2.0.0", "0.21.0"); // the PR #733 curated pairing — still coherent
    // bgfx >= 0.26.0 names core's `Blend.modulate2x`: core 2.0.0 is a compile break.
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("2.0.0", "0.26.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("2.0.0", "0.30.0"));
    try checkBgfxProviderFloors("1.32.0", "0.20.0"); // the #736 curated pairing — still coherent
    // bgfx >= 0.21.0 is contract-v2: the hard floor is core 2.0.0, so the
    // #736 core is rejected under the new provider default.
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("1.32.0", "0.21.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("1.28.0", "0.21.0"));
    // What #731 shipped: the bgfx 0.20.0 default over the core 1.28.0 scaffold default.
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("1.28.0", "0.20.0"));
    // What #731's examples pinned: bgfx 0.20.0 over core 1.26.0 — the compile break.
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("1.26.0", "0.20.0"));
    try std.testing.expectError(error.TestUnexpectedResult, checkBgfxProviderFloors("1.26.0", "0.15.0"));
    // Below every floor, nothing is asserted — old coherent pairings stay legal.
    try checkBgfxProviderFloors("1.26.0", "0.13.1");
}

test "init refuses --backend=bgfx --core-version=1.26.0 with a named diagnostic, accepts 2.1.0 — #736 review" {
    const bgfx = config.ProjectConfig.builtinProvider(.bgfx) orelse return error.TestUnexpectedResult;
    var buf: [512]u8 = undefined;
    var want_buf: [128]u8 = undefined;

    // The front-door failure: the hard floor is the one reported (it is the
    // actionable one), the diagnostic names backend + REAL provider version,
    // the floor, the requested core, and recommends the curated core. Under
    // the default provider (bgfx 0.56.0) the strictest hard floor is core
    // 3.2.0 (`video_frames`, bgfx >= 0.55.0) and every older core trips it.
    const v = (try backendCoreFloorViolation("bgfx", "1.26.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity);
    try std.testing.expectEqualStrings("3.2.0", v.core_floor);
    try std.testing.expectEqualStrings("3.2.0", v.recommended_core);
    const msg = v.describe(&buf);
    const want = try std.mem.print(&want_buf, "bgfx {s} requires labelle-core >= 3.2.0; got 1.26.0 (", .{bgfx.version});
    try std.testing.expect(std.mem.startsWith(u8, msg, want));
    try std.testing.expect(std.mem.indexOf(u8, msg, "video_frames") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "--core-version=3.2.0") != null);

    // The #736 curated core is now a compile break too (not a warning): the
    // default provider no longer compiles on it.
    const c = (try backendCoreFloorViolation("bgfx", "1.32.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, c.severity);
    try std.testing.expectEqualStrings("3.2.0", c.core_floor);
    // ...and so is the PR #733 curated core 2.0.0 under the 0.30.0 default:
    // it predates `Blend.modulate2x`.
    const v2 = (try backendCoreFloorViolation("bgfx", "2.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v2.severity);
    try std.testing.expectEqualStrings("3.2.0", v2.core_floor);
    // The older hard floors still apply to the providers they name.
    const m = (try providerCoreFloorViolation(.bgfx, "0.30.0", "2.0.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("2.1.0", m.core_floor);
    try std.testing.expect(std.mem.indexOf(u8, m.describe(&buf), "modulate2x") != null);
    // ...and core 3.1.0, the scaffold core before #954, trips the new one.
    const v31 = (try backendCoreFloorViolation("bgfx", "3.1.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v31.severity);
    try std.testing.expectEqualStrings("3.2.0", v31.core_floor);
    try std.testing.expect((try providerCoreFloorViolation(.bgfx, "0.54.0", "3.1.0")) == null);

    // The CURATED (warn-and-scaffold) severity still exists for the older
    // provider: bgfx 0.20.0 over core 1.28.0 builds, so it is a WARNING.
    const w = (try providerCoreFloorViolation(.bgfx, "0.20.0", "1.28.0")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.curated, w.severity);
    try std.testing.expectEqualStrings("1.32.0", w.core_floor);
    const wmsg = w.describe(&buf);
    try std.testing.expect(std.mem.indexOf(u8, wmsg, "is released against labelle-core >= 1.32.0; got 1.28.0") != null);
    try std.testing.expect(std.mem.indexOf(u8, wmsg, "requires") == null);

    // Accepted: the curated core, the scaffold's own default, and anything newer.
    try std.testing.expect((try backendCoreFloorViolation("bgfx", "3.2.0")) == null);
    try std.testing.expect((try backendCoreFloorViolation("bgfx", config.CORE_VERSION)) == null);
    try std.testing.expect((try backendCoreFloorViolation("bgfx", "3.2")) == null);

    // Not this validator's business: other backends, a non-release core pin,
    // a backend name the enum does not know (init's own parser rejects it).
    try std.testing.expect((try backendCoreFloorViolation("sdl", "1.26.0")) == null);
    try std.testing.expect((try backendCoreFloorViolation("null", "1.0.0")) == null);
    try std.testing.expect((try backendCoreFloorViolation("bgfx", "local:../labelle-core")) == null);
    try std.testing.expect((try backendCoreFloorViolation("klingon", "1.0.0")) == null);

    // A dotted-but-unparsable core pin surfaces as the named error, not a crash.
    try std.testing.expectError(error.UnparsableVersionPin, backendCoreFloorViolation("bgfx", "1.2.3.4"));
}

test "pinAtLeast normalizes the abbreviated `X.Y` pin form, and names a bad one — #683 review" {
    // `config.isSemverVersion` admits both of these, so `zig build test
    // -Dgfx_version=1.30` used to reach `catch unreachable` and crash with
    // no useful message.
    try std.testing.expect(config.isSemverVersion("1.30"));
    try std.testing.expect(try pinAtLeast("1.30", "1.30.0"));
    try std.testing.expect(try pinAtLeast("1.30", "1.28.0"));
    try std.testing.expect(!(try pinAtLeast("1.29", "1.30.0")));
    try std.testing.expect(try pinAtLeast("2.12.2", "2.12"));

    // The dotted non-semver form `isSemverVersion` also admits fails
    // cleanly rather than trapping.
    try std.testing.expect(config.isSemverVersion("1.2.3.4"));
    try std.testing.expectError(error.UnparsableVersionPin, pinAtLeast("1.2.3.4", "1.0.0"));
    try std.testing.expectError(error.UnparsableVersionPin, pinAtLeast("1.0.0", "1.2.3.4"));

    // And an abbreviated pin flows through the real guard.
    try checkTrioFloors("1.28", "2.13", "1.30");
}

// ── absent `.backend` defaults to bgfx (2026-09-27) ──────────────────

test "a project.labelle with NO .backend resolves to bgfx and the builtin bgfx 0.59.2 package" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Parse a real project.labelle source with the key absent, so the test
    // covers the ZON default and not just a struct literal.
    const src: [:0]const u8 =
        \\.{ .name = "g", .y_axis = .down, .core_version = "3.2.0", .engine_version = "6.2.2", .gfx_version = "3.0.0" }
    ;
    const cfg = try zon_owned.fromSliceAlloc(config.ProjectConfig, arena.allocator(), src, null, .{});

    // Mechanism: the key really is ABSENT (null), and it is
    // `effectiveBackend`'s no-package branch that picks bgfx — not an
    // explicit tag and not the `.backend_package` (no tag) branch.
    try std.testing.expect(cfg.backend == null);
    try std.testing.expect(cfg.backend_package == null);
    try std.testing.expectEqual(config.ProjectConfig.default_backend, cfg.effectiveBackend().?);
    try std.testing.expectEqual(config.Backend.bgfx, cfg.effectiveBackend().?);

    // ...and it resolves to the builtin official bgfx provider at 0.59.2.
    const bp = cfg.effectiveBackendPackage() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bgfx", bp.name);
    try std.testing.expectEqualStrings("github.com/labelle-toolkit/labelle-bgfx", bp.repo);
    try std.testing.expectEqualStrings("0.59.2", bp.version);
    try std.testing.expectEqual(config.Backend.bgfx, officialBackendOf(bp).?);
    try std.testing.expectEqualStrings("bgfx", cfg.backendName());
    try std.testing.expect(cfg.isEnumTagBacked());
    // The curated set passes the gate clean.
    try std.testing.expect(!(try verdict(cfg)).refused());
    try std.testing.expect(!(try verdict(cfg)).warned());

    // Controls: an explicit `.backend = .sdl` still selects sdl, and an
    // explicit `.backend_package` with no `.backend` has no tag at all
    // (#941) — the default flip does not touch package-selected backends.
    const sdl: config.ProjectConfig = .{ .name = "g", .backend = .sdl };
    try std.testing.expectEqual(config.Backend.sdl, sdl.effectiveBackend().?);
    try std.testing.expectEqualStrings("sdl", sdl.backendName());
    const pkg: config.ProjectConfig = .{ .name = "g", .backend_package = .{ .name = "acme_foo", .repo = "github.com/acme/foo", .version = "0.1.0" } };
    try std.testing.expectEqual(@as(?config.Backend, null), pkg.effectiveBackend());
    try std.testing.expectEqualStrings("acme_foo", pkg.backendName());
    try std.testing.expect(!pkg.isEnumTagBacked());
}

test "a project with NO .backend and a core below bgfx's floor is refused with a named diagnostic" {
    // BREAKING for projects that relied on the implicit pre-v0.117.0 default:
    // the same file now resolves to the builtin bgfx (0.58.0 today), whose
    // bgfx >= 0.26.0 hard floor is core 2.1.0.
    // `generate`/`check` run `enforce`, which must refuse BEFORE the build
    // with a message naming bgfx, the floor, and the fix — not let the
    // project die in the backend's material switch.
    const cfg: config.ProjectConfig = .{
        .name = "g",
        .core_version = "2.0.0",
        .engine_version = "3.0.1",
        .gfx_version = "2.0.0",
    };
    try std.testing.expect(cfg.backend == null);
    const vd = try verdict(cfg);
    try std.testing.expect(vd.refused());
    // WHICH table refused: the backend one (the 2.0.0 trio itself is coherent).
    try std.testing.expect(vd.trio == null);
    const v = vd.backend orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(FloorSeverity.compile_break, v.severity);
    try std.testing.expectEqualStrings("bgfx", v.backend);
    try std.testing.expectEqualStrings("0.59.2", v.backend_version);
    try std.testing.expectEqualStrings("3.2.0", v.core_floor);
    var buf: [512]u8 = undefined;
    const msg = v.describe(&buf);
    try std.testing.expect(std.mem.startsWith(u8, msg, "bgfx 0.59.2 requires labelle-core >= 3.2.0; got 2.0.0 ("));
    try std.testing.expect(std.mem.indexOf(u8, msg, "--core-version=3.2.0") != null);
    // (`enforce` is `verdict` + the log line; calling it here would log an
    // error, which the test runner counts as a failure.)

    // The same pins with a floorless `.backend = .sdl` added pass the
    // backend table (engine 3.0.1 is below its minimum release, #986).
    var floorless = cfg;
    floorless.backend = .sdl;
    const fv = try verdict(floorless);
    try std.testing.expect(fv.minimum_engine != null);
    try std.testing.expect(!withoutMinimums(fv).refused());
}

/// A verdict with the #986 minimum-release floors cleared, for the tests
/// that pin an older table's behaviour on releases now below the minimum.
fn withoutMinimums(v: Verdict) Verdict {
    var w = v;
    w.minimum_backend = null;
    w.minimum_engine = null;
    return w;
}

test "shared cursor engine requires core 2.2.0" {
    const hit = (try trioFloorViolation("2.1.0", "4.1.0", "2.2.0")).?;
    try std.testing.expectEqualStrings("2.2.0", hit.floor.floor);
    try std.testing.expectEqual(FloorSeverity.compile_break, hit.severity());
    try std.testing.expect((try trioFloorViolation("2.2.0", "4.1.0", "2.2.0")) == null);
    try std.testing.expect((try trioFloorViolation("2.1.0", "4.0.0", "2.2.0")) == null);
}
