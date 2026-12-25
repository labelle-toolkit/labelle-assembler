//! Discover game-owned materials, validate before emission, stage build support.
const std = @import("std");
const config = @import("config.zig");
const scanner = @import("scanner.zig");
const version_floors = @import("version_floors.zig");
const provider_requires = @import("provider_requires.zig");
pub const schema = @import("material_schema.zig");
/// Whether the selected backend can consume game-owned `.sc` materials.
///
/// Keyed off the `.bgfx` ENUM TAG, never `backendName()` (PR #733 review,
/// the same reasoning as #534's tag-keyed defaults): the name is the
/// resolved PACKAGE name, which a `.backend = .bgfx` project can override to
/// anything (`.backend_package = .{ .name = "bgfx_v2", .. }` — the in-tree v2
/// fixture — or a fork named `labelle-bgfx`). A literal `"bgfx"` string match
/// rejected every such compatible provider with `UnsupportedMaterialBackend`.
/// The tag survives the enum-as-shorthand resolution, so it is the reliable
/// "is bgfx" signal. `.null` is accepted because the tests target
/// (`testsTargetConfig`) force-substitutes it while the game still ships the
/// materials module.
///
/// LIMITATION (documented): a third-party bgfx-shaped
/// provider selected purely via `.backend_package` with `.backend` left unset
/// (no tag) is rejected unless its manifest declares `.game_materials`
/// (#1052), which is what replaces the tag; older releases need
/// `.backend = .bgfx` alongside the package.
pub fn requireBackend(cfg: config.ProjectConfig, declares_game_materials: bool) error{UnsupportedMaterialBackend}!void {
    if (declares_game_materials) return;
    switch (cfg.effectiveBackend() orelse return error.UnsupportedMaterialBackend) {
        .bgfx, .null => {},
        else => return error.UnsupportedMaterialBackend,
    }
}
/// The first labelle-bgfx release that implements material contract v2
/// (what `material_build.zig`'s generated module `@compileError`s without),
/// and the first labelle-core that declares it. Both pins must be at least
/// these for a project that owns `materials/`.
pub const min_bgfx_for_materials = "0.21.0";
pub const min_core_for_materials = "2.0.0";

pub const ContractError = error{ MaterialContractUnsupported, UnparsableVersionPin };

/// Reject, at GENERATE time, a project that owns materials but pins a
/// backend or core release that predates material contract v2 (PR #733 P1,
/// the "reject incompatible release pins" half). With the defaults
/// (`builtinProvider` bgfx 0.21.0 + the core 2.0.0 scaffold trio) this is
/// unreachable; an EXPLICIT `.backend_package` / `.core_version` that pins
/// an older release used to generate successfully and always fail at the
/// generated module's `@compileError` — a deep compile break instead of a
/// diagnostic naming the pin. Only release-shaped (semver) pins are
/// judged: a `local:…` checkout is resolved elsewhere and left alone. The
/// general generate-time floor check is labelle-assembler#739; this is the
/// materials-specific gate only.
///
/// Returns the offending side so the caller can name it; the tests target
/// (`.backend = .null`) is skipped like `requireBackend` skips it.
pub const ContractViolation = struct { what: []const u8, pinned: []const u8, floor: []const u8 };
/// The oldest labelle-bgfx this assembler generates for at all
/// (`version_floors.minimum_release_floors`), named by the toolchain error.
const bgfx_minimum_release: []const u8 = blk: {
    for (version_floors.minimum_release_floors) |f| {
        if (f.package == .backend and f.backend == .bgfx) break :blk f.at_least;
    }
    @compileError("no labelle-bgfx minimum release floor");
};
/// First official labelle-bgfx whose runtime reads the material toolchain's
/// container (v14): 0.46.0, the first on bgfx API 175 (#938).
pub const min_bgfx_for_material_toolchain = "0.46.0";
/// The material shaderc + GLSL profile for this project's bgfx.
///
/// Always the API 178 toolchain: it is the only one this assembler carries.
/// `toolchainViolation` rejects an official labelle-bgfx whose runtime cannot
/// read its container, so by the time this value is used the project's bgfx
/// is >= 0.46.0 (API 175+), a custom provider, or a non-semver (commit /
/// `local:`) pin. Those last two cannot be judged here; the runtime's
/// container check is the backstop.
pub fn toolchain(cfg: config.ProjectConfig) schema.Toolchain {
    _ = cfg;
    return schema.toolchain_api178;
}
/// The official labelle-bgfx pin of a project whose material shaders this
/// assembler cannot compile, or null.
///
/// Official labelle-bgfx with a semver pin below 0.46.0 links bgfx API 161 or
/// older (a pre-release/build pin is judged as its `MAJOR.MINOR.PATCH`,
/// `config.parsePin`, #783). Its runtime cannot read the toolchain's v14
/// containers (see `schema.Toolchain`), so generating would produce a build
/// that loads none of its materials. Such a release is below the minimum
/// this assembler generates for anyway (0.52.0); this names the pin in
/// materials terms instead of leaving the failure to the runtime.
pub fn toolchainViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?[]const u8 {
    if (notBgfxTag(cfg)) return null;
    const bp = cfg.effectiveBackendPackage() orelse return null;
    if (!isOfficialBgfx(bp) or !config.isTagVersion(bp.version)) return null;
    return if (try config.pinAtLeast(bp.version, min_bgfx_for_material_toolchain)) null else bp.version;
}
/// A `.backend` tag that says this is some other backend. No tag at all (only
/// a `.backend_package`) is not one: such a project gets here when its
/// manifest declares `.game_materials` (#1052).
fn notBgfxTag(cfg: config.ProjectConfig) bool {
    const tag = cfg.effectiveBackend() orelse return false;
    return tag != .bgfx;
}
pub fn contractViolation(cfg: config.ProjectConfig) error{UnparsableVersionPin}!?ContractViolation {
    if (notBgfxTag(cfg)) return null;
    if (cfg.effectiveBackendPackage()) |bp| {
        // The 0.21.0 floor is a fact about the OFFICIAL labelle-bgfx release
        // train only. A custom provider (`.backend_package` on another repo)
        // carries its OWN semver — comparing e.g. acme/bgfx 0.1.0 against
        // 0.21.0 would reject a contract-v2-capable provider as an obsolete
        // labelle-bgfx (#733 review, round 3). Such a provider is validated
        // by the generated module's `MATERIAL_CONTRACT_VERSION == 2` guard,
        // which covers arbitrary providers.
        if (isOfficialBgfx(bp) and config.isTagVersion(bp.version) and !try config.pinAtLeast(bp.version, min_bgfx_for_materials))
            return .{ .what = "labelle-bgfx", .pinned = bp.version, .floor = min_bgfx_for_materials };
    }
    if (config.isTagVersion(cfg.core_version) and !try config.pinAtLeast(cfg.core_version, min_core_for_materials))
        return .{ .what = "labelle-core", .pinned = cfg.core_version, .floor = min_core_for_materials };
    return null;
}
/// The resolved provider IS the official labelle-bgfx release train: the
/// builtin provider's repo (the enum-as-shorthand default, or an explicit
/// `.backend_package` that pins that same repo). Keyed off the REPO, never
/// the package name — the name is configurable (`requireBackend`).
///
/// Compared through `config.sameRemote`, never `std.mem.eql` (#742):
/// `parseProjectConfig` keeps `PluginDep.repo` verbatim and the fetch path
/// clones `github.com/labelle-toolkit/labelle-bgfx`,
/// `https://github.com/…/labelle-bgfx` and `….git` alike — so a raw string
/// compare classified those spellings of the OFFICIAL repo as a custom
/// provider, skipped `contractViolation`, and let an old pin fail at the
/// generated `MATERIAL_CONTRACT_VERSION` guard instead of at generate with
/// the pin named.
pub fn isOfficialBgfx(bp: config.PluginDep) bool {
    const official = config.ProjectConfig.builtinProvider(.bgfx) orelse return false;
    return config.sameRemote(bp.repo, official.repo);
}

test "isOfficialBgfx accepts every spelling of the official repo, rejects a custom provider — #742" {
    const official = config.ProjectConfig.builtinProvider(.bgfx) orelse return error.TestUnexpectedResult;
    // The `https://` and `.git` spellings the fetch path accepts are the
    // OFFICIAL train, so the materials floor gate judges them.
    inline for (.{
        "github.com/labelle-toolkit/labelle-bgfx",
        "https://github.com/labelle-toolkit/labelle-bgfx",
        "https://github.com/labelle-toolkit/labelle-bgfx.git",
        "github.com/labelle-toolkit/labelle-bgfx.git",
    }) |spelling| {
        try std.testing.expect(isOfficialBgfx(.{ .name = "bgfx", .repo = spelling, .version = "0.20.0" }));
    }
    try std.testing.expect(isOfficialBgfx(official));

    // A genuinely custom provider carries its own semver and stays custom —
    // the generated module's contract guard covers it instead.
    inline for (.{
        "github.com/acme/labelle-bgfx",
        "https://github.com/acme/labelle-bgfx.git",
        "local:../labelle-bgfx",
    }) |custom| {
        try std.testing.expect(!isOfficialBgfx(.{ .name = "bgfx", .repo = custom, .version = "0.1.0" }));
    }
}

test "contractViolation names an OLD official bgfx pinned with the `https://…/.git` spelling — #742" {
    // BEFORE: the raw-string compare made this a custom provider, the gate
    // returned null, and the project failed at the generated
    // `MATERIAL_CONTRACT_VERSION == 2` guard deep inside the build.
    const cfg: config.ProjectConfig = .{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "https://github.com/labelle-toolkit/labelle-bgfx.git", .version = "0.20.0" },
        .core_version = "2.0.0",
        .engine_version = "3.0.0",
        .gfx_version = "2.0.0",
    };
    const v = (try contractViolation(cfg)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("labelle-bgfx", v.what);
    try std.testing.expectEqualStrings("0.20.0", v.pinned);
    try std.testing.expectEqualStrings(min_bgfx_for_materials, v.floor);
    try std.testing.expectError(error.MaterialContractUnsupported, requireContract(cfg));

    // A contract-v2 pin in the same spelling is still accepted (the fix
    // normalizes the spelling; it does not reject the repo).
    var ok = cfg;
    ok.backend_package = .{ .name = "bgfx", .repo = "https://github.com/labelle-toolkit/labelle-bgfx.git", .version = min_bgfx_for_materials };
    try std.testing.expect((try contractViolation(ok)) == null);

    // A CUSTOM provider on its own semver is still left to the generated
    // guard — the normalization must not widen the gate.
    var custom = cfg;
    custom.backend_package = .{ .name = "bgfx", .repo = "github.com/acme/bgfx-provider", .version = "0.1.0" };
    try std.testing.expect((try contractViolation(custom)) == null);
}
pub fn requireContract(cfg: config.ProjectConfig) ContractError!void {
    if (try contractViolation(cfg)) |_| return error.MaterialContractUnsupported;
}
pub fn stage(a: std.mem.Allocator, game_dir: []const u8, target_dir: []const u8, cfg: config.ProjectConfig) ![][]const u8 {
    const io = config.globalIo();
    const root = try std.fs.path.join(a, &.{ game_dir, "materials" });
    defer a.free(root);
    var dir = std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return a.alloc([]const u8, 0),
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    // Shader targets the platform needs, checked here so a missing variant
    // fails `labelle generate` instead of the Zig build (#812). Only the
    // platforms decidable without `-Dtarget` (android, wasm); desktop's
    // mtl-vs-spv choice waits for `material_build.create`, which checks the
    // same rule (`schema.missingTargetsMessage`) against the real target.
    var missing_targets = false;
    var uniforms = schema.UniformRegistry{ .allocator = a };
    defer uniforms.deinit();
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or entry.name[0] == '.') continue;
        const rel = try std.fs.path.join(a, &.{ entry.name, "material.json" });
        defer a.free(rel);
        const bytes = dir.readFileAlloc(io, rel, a, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer a.free(bytes);
        if (!schema.materialName(entry.name)) {
            std.log.err("materials/{s}: expected identifier directory name (max 63 bytes; generated-symbol names are reserved)", .{entry.name});
            return error.InvalidMaterialName;
        }
        for (names.items) |n| if (std.ascii.eqlIgnoreCase(n, entry.name)) {
            // Case-insensitive: the generated module exports one Zig decl per
            // folder, and a case-only difference collides on the many hosts
            // whose filesystems fold case.
            std.log.err("materials/{s}: collides with materials/{s} (material folder names must be unique ignoring case)", .{ entry.name, n });
            return error.DuplicateMaterialName;
        };
        const parsed = schema.parse(a, bytes) catch |err| {
            std.log.err("materials/{s}: {s}", .{ rel, @errorName(err) });
            return err;
        };
        defer parsed.deinit();
        if (try uniforms.check(entry.name, parsed.value)) |msg| {
            defer a.free(msg);
            std.log.err("{s}", .{msg});
            return error.MaterialUniformShapeMismatch;
        }
        const fragment = try std.fs.path.join(a, &.{ entry.name, parsed.value.fragment });
        defer a.free(fragment);
        dir.access(io, fragment, .{}) catch |err| {
            std.log.err("materials/{s}: fragment '{s}' unavailable ({s})", .{ rel, parsed.value.fragment, @errorName(err) });
            return error.MissingMaterialFragment;
        };
        if (try schema.missingTargetsMessage(a, entry.name, @tagName(cfg.platform), null, parsed.value.targets)) |msg| {
            defer a.free(msg);
            // Silenced in tests (a logged err fails the test runner), like component_collisions.
            if (!@import("builtin").is_test) std.log.err("{s}", .{msg});
            missing_targets = true;
        }
        const name = try a.dupe(u8, entry.name);
        errdefer a.free(name);
        try names.append(a, name);
    }
    if (names.items.len != 0) {
        const declared = blk: {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const m = try provider_requires.manifest(arena.allocator(), cfg, game_dir) orelse break :blk false;
            break :blk m.game_materials;
        };
        requireBackend(cfg, declared) catch |err| {
            std.log.err("game-owned .sc materials need a backend that supports them: bgfx, or one whose backend.manifest.v2.zon declares `.game_materials = true` (selected backend: {s})", .{cfg.backendName()});
            return err;
        };
        if (try contractViolation(cfg)) |v| {
            std.log.err("materials/: game-owned materials require material contract v2 (labelle-bgfx >= {s} on labelle-core >= {s}); project pins {s} {s}. Bump the pin, or drop it to take the default.", .{ min_bgfx_for_materials, min_core_for_materials, v.what, v.pinned });
            return error.MaterialContractUnsupported;
        }
        if (try toolchainViolation(cfg)) |pinned| {
            // Silenced in tests (a logged err fails the test runner).
            if (!@import("builtin").is_test) std.log.err("materials/: project pins labelle-bgfx {s}, whose bgfx runtime cannot load the shaders this assembler compiles (bgfx API {s}, shader container v14; readable from labelle-bgfx {s}). Pin labelle-bgfx >= {s}, the oldest release this assembler supports.", .{ pinned, schema.toolchain_api178.api, min_bgfx_for_material_toolchain, bgfx_minimum_release });
            return error.MaterialToolchainUnavailable;
        }
        if (missing_targets) return error.MissingMaterialShaderTargets;
        std.mem.sort([]const u8, names.items, {}, struct {
            fn less(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.less);
        try scanner.linkDir(a, game_dir, target_dir, "materials");
        try scanner.writeFile(target_dir, "material_build.zig", @embedFile("material_build.zig"));
        try scanner.writeFile(target_dir, "material_schema.zig", @embedFile("material_schema.zig"));
    }
    return names.toOwnedSlice(a);
}
pub fn emit(w: *std.Io.Writer, names: []const []const u8, platform: []const u8, tc: schema.Toolchain) !void {
    if (names.len == 0) return;
    try w.writeAll("    const materials_mod = @import(\"material_build.zig\").create(b, target, optimize, core_mod, &.{\n");
    for (names) |name| try w.print("        .{{ .name = \"{s}\", .json = @embedFile(\"materials/{s}/material.json\") }},\n", .{ name, name });
    try w.print("    }}, \"{s}\", \"{s}\", \"{s}\");\n    overrideImport(game_mod, \"materials\", materials_mod);\n", .{ platform, tc.glsl_profile, tc.api });
}
pub fn emitImport(w: *std.Io.Writer, names: []const []const u8, artifact: []const u8) !void {
    if (names.len != 0) try w.print("    {s}.root_module.addImport(\"materials\", materials_mod);\n", .{artifact});
}

test "materials build emission has explicit embedded descriptors and empty no-op" {
    _ = schema;
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    try emit(&out.writer, &.{}, "desktop", schema.toolchain_api178);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try emit(&out.writer, &.{ "fog", "lamp" }, "desktop", schema.toolchain_api178);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "materials/fog/material.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "materials/lamp/material.json") != null);
    // The toolchain's GLSL profile and API reach material_build.create.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "}, \"desktop\", \"330\", \"178\");") != null);
}

test "toolchain: one material shaderc (bgfx API 178); an official labelle-bgfx below 0.46.0 is a violation" {
    const bgfx_repo = (config.ProjectConfig.builtinProvider(.bgfx) orelse return error.TestUnexpectedResult).repo;
    const T = struct {
        fn pinned(repo: []const u8, version: []const u8) config.ProjectConfig {
            return .{ .name = "g", .backend = .bgfx, .backend_package = .{ .name = "bgfx", .repo = repo, .version = version } };
        }
    };
    // Below 0.46.0 the game links bgfx API 161 or older, whose runtime cannot
    // read v14 containers: there is no second toolchain to select, and the
    // pin is reported as a violation (which `stage` turns into a generate
    // error).
    try std.testing.expectEqualStrings(schema.toolchain_api178.url, toolchain(T.pinned(bgfx_repo, "0.45.0")).url);
    try std.testing.expectEqualStrings("0.45.0", (try toolchainViolation(T.pinned(bgfx_repo, "0.45.0"))).?);
    try std.testing.expectEqualStrings("0.45.9", (try toolchainViolation(T.pinned(bgfx_repo, "0.45.9"))).?);
    try std.testing.expectEqualStrings("0.24.0", (try toolchainViolation(T.pinned(bgfx_repo, "0.24.0"))).?);
    try std.testing.expectEqualStrings("0.23.2", (try toolchainViolation(T.pinned(bgfx_repo, "0.23.2"))).?);
    try std.testing.expectEqualStrings("0.21.0", (try toolchainViolation(T.pinned("https://github.com/labelle-toolkit/labelle-bgfx.git", "0.21.0"))).?);
    // From 0.46.0: API 175+, container v14, GLSL 330. Every spelling of the
    // official repo is judged the same (#742).
    try std.testing.expectEqualStrings(schema.toolchain_api178.url, toolchain(T.pinned(bgfx_repo, "0.46.0")).url);
    try std.testing.expectEqualStrings("330", toolchain(T.pinned("https://github.com/labelle-toolkit/labelle-bgfx.git", "0.52.0")).glsl_profile);
    try std.testing.expect((try toolchainViolation(T.pinned(bgfx_repo, "0.46.0"))) == null);
    try std.testing.expect((try toolchainViolation(T.pinned("https://github.com/labelle-toolkit/labelle-bgfx.git", "0.61.0"))) == null);
    // No pin: the builtin provider's default, which must read v14.
    try std.testing.expect((try toolchainViolation(.{ .name = "g", .backend = .bgfx })) == null);
    try std.testing.expectEqualStrings(schema.toolchain_api178.url, toolchain(.{ .name = "g", .backend = .bgfx }).url);
    // A custom provider or a non-semver pin cannot be judged: newest toolchain.
    try std.testing.expectEqualStrings(schema.toolchain_api178.url, toolchain(T.pinned("github.com/acme/bgfx", "0.1.0")).url);
    try std.testing.expectEqualStrings(schema.toolchain_api178.url, toolchain(T.pinned("local:../labelle-bgfx", "main")).url);
    try std.testing.expect((try toolchainViolation(T.pinned("github.com/acme/bgfx", "0.1.0"))) == null);
    try std.testing.expect((try toolchainViolation(T.pinned("local:../labelle-bgfx", "main"))) == null);
    // Not a bgfx project: nothing to judge.
    try std.testing.expect((try toolchainViolation(.{ .name = "g", .backend = .sdl })) == null);
}

test "requireBackend: keyed off the .bgfx enum tag, not the resolved package name (#733 P2)" {
    // A `.backend = .bgfx` project whose provider package is NOT literally named
    // "bgfx" — the in-tree v2 fixture spelling this repo itself uses — must be
    // accepted: the tag is the identity, the name is configurable.
    try requireBackend(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
    }, false);
    // Plain enum-as-shorthand default and the tests-target `.null` substitution.
    try requireBackend(.{ .name = "g", .backend = .bgfx }, false);
    try requireBackend(.{ .name = "g", .backend = .null }, false);
    // A non-bgfx backend is still rejected — including one whose PACKAGE is
    // named "bgfx" (the name must not be the signal in either direction).
    try std.testing.expectError(error.UnsupportedMaterialBackend, requireBackend(.{ .name = "g", .backend = .sdl }, false));
    try std.testing.expectError(error.UnsupportedMaterialBackend, requireBackend(.{
        .name = "g",
        .backend = .sdl,
        .backend_package = .{ .name = "bgfx", .repo = "local:backends/bgfx_v2" },
    }, false));
}

test "requireBackend: a backend whose manifest declares .game_materials needs no tag (#1052)" {
    const cfg: config.ProjectConfig = .{ .name = "g", .backend_package = .{ .name = "acme", .repo = "github.com/acme/render", .version = "1.0.0" } };
    try std.testing.expectError(error.UnsupportedMaterialBackend, requireBackend(cfg, false));
    try requireBackend(cfg, true);
}

test "an official bgfx pin with no `.backend` tag is still held to the materials floors (#1052)" {
    var cfg: config.ProjectConfig = .{
        .name = "g",
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.20.0" },
        .core_version = "2.1.0",
    };
    try std.testing.expectEqualStrings("labelle-bgfx", (try contractViolation(cfg)).?.what);
    try std.testing.expectEqualStrings("0.20.0", (try toolchainViolation(cfg)).?);
    cfg.backend_package.?.version = "0.61.0";
    try std.testing.expect((try contractViolation(cfg)) == null);
    try std.testing.expect((try toolchainViolation(cfg)) == null);
}

test "contractViolation: an explicit pre-contract-v2 bgfx or core pin is rejected at generate time; defaults and local pins pass (#733 P1)" {
    // The defaults: builtinProvider bgfx + the scaffold core — unreachable.
    try std.testing.expect((try contractViolation(.{ .name = "g", .backend = .bgfx })) == null);
    try requireContract(.{ .name = "g", .backend = .bgfx });
    // An explicit OLD backend pin (what material-demo / pack-city carry) with
    // materials/ → named, not a deep @compileError.
    const old_bgfx = try contractViolation(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.20.0" },
        .core_version = "2.0.0",
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("labelle-bgfx", old_bgfx.what);
    try std.testing.expectEqualStrings("0.20.0", old_bgfx.pinned);
    try std.testing.expectEqualStrings("0.21.0", old_bgfx.floor);
    // An explicit OLD core under a new backend.
    const old_core = try contractViolation(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.21.0" },
        .core_version = "1.32.0",
    }) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("labelle-core", old_core.what);
    try std.testing.expectEqualStrings("1.32.0", old_core.pinned);
    try std.testing.expectError(error.MaterialContractUnsupported, requireContract(.{ .name = "g", .backend = .bgfx, .core_version = "1.32.0" }));
    // The released pair, and anything newer, passes; an abbreviated pin too.
    try requireContract(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.21.0" },
        .core_version = "2.0.0",
    });
    try requireContract(.{ .name = "g", .backend = .bgfx, .core_version = "2.1" });
    // Non-release pins are resolved elsewhere — not judged here.
    try requireContract(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx", .repo = "local:../labelle-bgfx", .version = "local:../labelle-bgfx" },
        .core_version = "local:../labelle-core",
    });
    // The tests target substitutes `.null`; other backends are `requireBackend`'s business.
    try requireContract(.{ .name = "g", .backend = .null, .core_version = "1.26.0" });
    try requireContract(.{ .name = "g", .backend = .sdl, .core_version = "1.26.0" });
    // A dotted-but-unparsable pin surfaces as the named error, not a crash.
    try std.testing.expectError(error.UnparsableVersionPin, requireContract(.{ .name = "g", .backend = .bgfx, .core_version = "1.2.3.4" }));
}

test "contractViolation: the 0.21.0 floor applies to the OFFICIAL labelle-bgfx only — a custom provider's own semver is not judged (#733 round 3)" {
    // A compatible custom provider with its own version line, selected by a
    // `.backend = .bgfx` project: ACCEPTED at generate (the generated
    // MATERIAL_CONTRACT_VERSION guard validates it instead).
    try requireContract(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx_v2", .repo = "github.com/acme/bgfx", .version = "0.1.0" },
        .core_version = "2.0.0",
    });
    try std.testing.expect(!isOfficialBgfx(.{ .name = "bgfx_v2", .repo = "github.com/acme/bgfx", .version = "0.1.0" }));
    // The official train, pinned explicitly or via the default, is judged:
    // 0.20.0 still rejected, whatever the package is CALLED.
    try std.testing.expect(isOfficialBgfx(config.ProjectConfig.builtinProvider(.bgfx).?));
    const v = (try contractViolation(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx_v2", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.20.0" },
        .core_version = "2.0.0",
    })) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("labelle-bgfx", v.what);
    try std.testing.expectEqualStrings("0.20.0", v.pinned);
    // The core floor is about labelle-core itself and still applies under a
    // custom provider.
    try std.testing.expectError(error.MaterialContractUnsupported, requireContract(.{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx_v2", .repo = "github.com/acme/bgfx", .version = "0.1.0" },
        .core_version = "1.32.0",
    }));
}

test "stage: materials on an official labelle-bgfx below 0.46.0 (bgfx API 161 or older) fail generate, not the build" {
    const tio = std.testing.io;
    const T = struct {
        fn run(bgfx_version: []const u8) ![][]const u8 {
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(tio, "game/materials/room_lamp");
            try tmp.dir.createDirPath(tio, "out");
            try tmp.dir.writeFile(tio, .{ .sub_path = "game/materials/room_lamp/material.json", .data = "{\"version\":1,\"fragment\":\"lamp.sc\",\"targets\":[\"essl\"]}" });
            try tmp.dir.writeFile(tio, .{ .sub_path = "game/materials/room_lamp/lamp.sc", .data = "void main() {}\n" });
            const root = try tmp.dir.realPathFileAlloc(tio, ".", a);
            defer a.free(root);
            const game = try std.fs.path.join(a, &.{ root, "game" });
            defer a.free(game);
            const out = try std.fs.path.join(a, &.{ root, "out" });
            defer a.free(out);
            const official = config.ProjectConfig.builtinProvider(.bgfx).?;
            return stage(a, game, out, .{ .name = "g", .backend = .bgfx, .backend_package = .{ .name = "bgfx", .repo = official.repo, .version = bgfx_version } });
        }
    };
    // 0.21.0-0.45.x pass the material contract floor but cannot read v14.
    try std.testing.expectError(error.MaterialToolchainUnavailable, T.run("0.45.0"));
    try std.testing.expectError(error.MaterialToolchainUnavailable, T.run("0.23.2"));
    try std.testing.expectError(error.MaterialToolchainUnavailable, T.run("0.21.0"));
    const ok = try T.run(min_bgfx_for_material_toolchain);
    defer scanner.freeNames(std.testing.allocator, ok);
    try std.testing.expectEqual(@as(usize, 1), ok.len);
}

test "stage: an Android material needs essl AND spv at generate time; wasm essl-only still passes (#812)" {
    const a = std.testing.allocator;
    const tio = std.testing.io;
    const T = struct {
        fn run(targets: []const u8, platform: config.Platform) ![][]const u8 {
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(tio, "game/materials/room_lamp");
            try tmp.dir.createDirPath(tio, "out");
            const json = try std.testing.allocator.print("{{\"version\":1,\"fragment\":\"lamp.sc\",\"targets\":{s}}}", .{targets});
            defer std.testing.allocator.free(json);
            try tmp.dir.writeFile(tio, .{ .sub_path = "game/materials/room_lamp/material.json", .data = json });
            try tmp.dir.writeFile(tio, .{ .sub_path = "game/materials/room_lamp/lamp.sc", .data = "void main() {}\n" });
            const root = try tmp.dir.realPathFileAlloc(tio, ".", std.testing.allocator);
            defer std.testing.allocator.free(root);
            const game = try std.fs.path.join(std.testing.allocator, &.{ root, "game" });
            defer std.testing.allocator.free(game);
            const out = try std.fs.path.join(std.testing.allocator, &.{ root, "out" });
            defer std.testing.allocator.free(out);
            return stage(std.testing.allocator, game, out, .{ .name = "g", .backend = .bgfx, .platform = platform });
        }
    };
    try std.testing.expectError(error.MissingMaterialShaderTargets, T.run("[\"essl\"]", .android));
    const ok = try T.run("[\"essl\",\"spv\"]", .android);
    defer scanner.freeNames(a, ok);
    try std.testing.expectEqual(@as(usize, 1), ok.len);
    const web = try T.run("[\"essl\"]", .wasm);
    defer scanner.freeNames(a, web);
    try std.testing.expectEqual(@as(usize, 1), web.len);
    // Desktop is decided by -Dtarget, so generate leaves it to the build graph.
    const desk = try T.run("[\"essl\"]", .desktop);
    defer scanner.freeNames(a, desk);
    try std.testing.expectEqual(@as(usize, 1), desk.len);
}
