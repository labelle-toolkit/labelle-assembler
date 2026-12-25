//! `labelle-assembler describe` — the backend/target facts of a project,
//! answered by the assembler itself (labelle-cli RFC #471, item D1).
//!
//! ## Why the assembler answers this
//!
//! The CLI used to re-derive these facts from its own mirror of the
//! assembler's enums, and the two drifted. RFC #471 finding 4 is the
//! concrete case: a third-party `.backend_package = .{ .name = "acme" }`
//! project with no `.backend` generates into `.labelle/acme_desktop`
//! (`backendName()`), while the CLI computed `.labelle/bgfx_desktop`
//! (`@tagName(default_backend)`). `describe` makes the assembler the single
//! source of those facts: the CLI asks, and never re-derives.
//!
//! Every answer here goes through the SAME code `generate` uses:
//!
//!   * backend identity: `ProjectConfig.effectiveBackendPackage()` (the
//!     `.backend` shorthand via `builtinProvider`, an explicit
//!     `.backend_package`, `default_backend`) and `backendName()`;
//!   * target dir: `<backendName()>_<target>`, the exact `allocPrint` that
//!     `generate` (root.zig) and `cmdGenerate` (main.zig) use;
//!   * asset format: `asset_compression.formatFor(platform)`;
//!   * support: `capabilities.requiredCapabilities` checked against the
//!     provider's declared `.capabilities` with `capabilities.validate`'s
//!     rules, plus the v2 manifest's `.platforms.<target>` entry
//!     (`manifest_v2_splice.platformEntry`, the gate that raises
//!     `error.V2PlatformUnsupported` during generation).
//!
//! ## Offline, config-only
//!
//! `describe` fetches nothing, writes nothing, and never generates. It reads
//! `project.labelle`, and — only when the backend package is already on
//! disk — that package's manifest. Package location is
//! `backend_registry.resolveBackendPackage`, which is pure path math over
//! the cache (`cache/resolve.zig`: "no git, no network, no writes").
//!
//! When the package is NOT installed, the declared capabilities come from
//! a snapshot of the first-party manifests at their `builtinProvider`
//! default versions (`builtin_snapshots` below). A third-party package that
//! is not installed has no knowable capabilities; like `validate`'s
//! back-compat rule for a provider that declares none, it reads as
//! supported, and `capabilities_source = "unknown"` says the answer is
//! unverified.
//!
//! Resolved GUI requirements (`.raw_gui_adapter`) are NOT part of the
//! answer: resolving the GUI plugin reads its `gui.labelle` from the
//! package cache, and the question `describe` answers is backend × target.

const std = @import("std");
const config = @import("config.zig");
const removed_studio = @import("removed_studio.zig");
const removed_targets = @import("removed_targets.zig");
const capabilities = @import("capabilities.zig");
const backend_registry = @import("backend_registry.zig");
const manifest_v2 = @import("codegen/manifest_v2.zig");
const manifest_splice = @import("codegen/manifest_splice.zig");
const provider_contracts = @import("root/provider_contracts.zig");
const path_key = @import("cache/path_key.zig");

const Capability = config.Capability;
const ProjectConfig = config.ProjectConfig;

/// JSON schema tag, emitted as the document's first key so a consumer can
/// refuse a shape it does not know.
pub const SCHEMA = "labelle.describe/v1";

/// Where `supported` got the provider's declared capabilities from.
pub const CapabilitySource = enum {
    /// The installed package's `backend.manifest.v2.zon`.
    manifest,
    /// Not installed; a first-party backend at its `builtinProvider`
    /// default version, answered from `builtin_snapshots`.
    builtin,
    /// No declared set was read: not installed and not a known first-party
    /// version, or installed without a readable v2 manifest.
    unknown,
};

pub const Description = struct {
    /// The target name as asked.
    target: []const u8,
    /// `.labelle/<backendName()>_<target>`, relative to the project root.
    target_dir: []const u8,
    backend: Backend,
    /// The backend package's directory, present only when it is on disk.
    package_dir: ?[]const u8,
    asset_format: config.AssetFormat,
    supported: bool,
    /// Why `supported` is false. Null when supported.
    reason: ?[]const u8,
    capabilities_source: CapabilitySource,
    /// The error name when the package directory could not be probed for a
    /// reason other than "missing" (then `supported` is false and `reason`
    /// carries it). Human output only; the JSON reports it via `reason`.
    package_access_error: ?[]const u8 = null,

    pub const Backend = struct {
        /// `backendName()` — the package name, e.g. "bgfx" or "acme".
        name: []const u8,
        /// Canonical provider id (`labelle.bgfx`), from the manifest when
        /// installed, derived for a first-party backend otherwise, else null.
        id: ?[]const u8,
        repo: ?[]const u8,
        version: ?[]const u8,
        /// The resolved directory of a `local:` / `@` package, else null.
        local_path: ?[]const u8,
    };
};

/// The target names this assembler can generate for. Today these are the
/// `Platform` tags; the CLI treats targets as strings (RFC #471 §3), and
/// making the codegen string-keyed is AS5, out of scope here.
pub fn parseTarget(target: []const u8) ?config.Platform {
    return std.meta.stringToEnum(config.Platform, target);
}

/// " desktop android wasm" — the accepted target names, for messages.
pub const target_list = blk: {
    var out: []const u8 = "";
    for (@typeInfo(config.Platform).@"enum".field_names) |f_name| out = out ++ " " ++ f_name;
    break :blk out;
};

/// The generated target directory name (without `.labelle/`), exactly as
/// `generate` computes it.
pub fn targetDirName(allocator: std.mem.Allocator, cfg: ProjectConfig, target: []const u8) ![]const u8 {
    return allocator.print("{s}_{s}", .{ cfg.backendName(), target });
}

/// A first-party manifest's `.capabilities`, recorded at the version
/// `builtinProvider` defaults to. Used ONLY when that package is not
/// installed. The test "builtin snapshots track builtinProvider" fails the
/// moment a default version moves without this table moving with it.
const BuiltinSnapshot = struct {
    backend: config.Backend,
    version: []const u8,
    capabilities: []const Capability,
};

const builtin_snapshots = [_]BuiltinSnapshot{
    // labelle-bgfx v0.59.2 backend.manifest.v2.zon
    .{ .backend = .bgfx, .version = "0.59.2", .capabilities = &.{ .android, .surface_loss, .compressed_textures, .screenshots, .raw_gui_adapter, .wasm } },
    // labelle-wgpu v0.9.0 backend.manifest.v2.zon
    .{ .backend = .wgpu, .version = "0.9.0", .capabilities = &.{ .compressed_textures, .screenshots, .audio_ogg, .fonts, .wasm } },
    // labelle-null v0.5.0
    .{ .backend = .null, .version = "0.5.0", .capabilities = &.{.headless} },
    // labelle-sdl v0.8.1 (an explicit empty `.capabilities`: enforced)
    .{ .backend = .sdl, .version = "0.8.1", .capabilities = &.{} },
};

/// The snapshot for `bp` when it is a first-party package at its default
/// version from its official repo, else null.
///
/// "Official repo" is the identity check's classification
/// (`backend_registry.repoIsOfficialOrLocal`, the gate behind
/// `error.ReservedProviderNamespace`), NOT the looser `sameRemote`
/// normalisation: a spelling such as `git+https://github.com/labelle-toolkit/…`
/// fetches the same repository, but the identity check rejects its
/// `labelle.*` id, so `generate` would refuse it once installed. Answering it
/// from the first-party snapshot would report "supported" for a project
/// `generate` refuses (#777). `local:` repos are excluded too: a dev checkout
/// is not the released first-party manifest the snapshot records.
fn builtinSnapshot(bp: config.PluginDep) ?BuiltinSnapshot {
    if (bp.isLocal()) return null;
    if (!backend_registry.repoIsOfficialOrLocal(bp.repo)) return null;
    for (builtin_snapshots) |s| {
        const official = ProjectConfig.builtinProvider(s.backend) orelse continue;
        if (!std.mem.eql(u8, bp.name, official.name)) continue;
        if (!std.mem.eql(u8, bp.version, s.version)) continue;
        // Same classification first (above), then the same repository.
        if (!config.sameRemote(bp.repo, official.repo)) continue;
        return s;
    }
    return null;
}

/// Where the backend package directory stands on disk.
const PackageState = union(enum) {
    installed,
    /// `FileNotFound`: the ONLY state that selects the snapshot fallback.
    missing,
    /// Any other access error (permission denied, I/O, bad name, ...). The
    /// package may well be there; describe cannot tell, so it must not
    /// answer from the snapshot as if it were absent (#777).
    inaccessible: anyerror,
};

pub const AccessFn = *const fn (path: []const u8) std.Io.Dir.AccessError!void;

fn defaultAccess(path: []const u8) std.Io.Dir.AccessError!void {
    return std.Io.Dir.cwd().access(config.globalIo(), path, .{});
}

fn packageState(access: AccessFn, path: []const u8) PackageState {
    access(path) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .{ .inaccessible = err },
    };
    return .installed;
}

/// Answer `describe` for `cfg` and `target`. `project_dir` anchors
/// `local:` paths exactly as generation does. Every returned string is
/// owned by `arena`.
pub fn describe(arena: std.mem.Allocator, cfg_in: ProjectConfig, project_dir: []const u8, target: []const u8) !Description {
    const env = config.globalEnviron().getAlloc(arena, removed_studio.env_var) catch null;
    return describeWith(arena, cfg_in, project_dir, target, .{ .editor_preview_env = env });
}

pub const Options = struct {
    /// The `LABELLE_EDITOR_PREVIEW` value (null: unset). `describe` reads
    /// the process environment; tests pass it explicitly. labelle-studio's
    /// editor-preview build was removed (#916): a wasm target that still
    /// carries it fails `generate`, and `describe` reports the same.
    editor_preview_env: ?[]const u8 = null,
    /// How the package directory is probed. Tests inject access errors a
    /// real filesystem cannot produce portably (e.g. permission denied when
    /// CI runs as root).
    access: AccessFn = defaultAccess,
};

/// `describe` with the environment and probe options supplied.
pub fn describeWith(arena: std.mem.Allocator, cfg_in: ProjectConfig, project_dir: []const u8, target: []const u8, opts: Options) !Description {
    var desc = try describeTarget(arena, cfg_in, project_dir, target, opts);
    // `generate` refuses a wasm target carrying LABELLE_EDITOR_PREVIEW=1
    // before any provider check (labelle-assembler#916), so that is the
    // reason it fails, whatever else the provider check would say.
    if (parseTarget(target) == .wasm and removed_studio.envRequests(opts.editor_preview_env)) {
        desc.supported = false;
        desc.reason = removed_studio.env_message;
    }
    return desc;
}

fn describeTarget(arena: std.mem.Allocator, cfg_in: ProjectConfig, project_dir: []const u8, target: []const u8, opts: Options) !Description {
    var cfg = cfg_in;
    const platform = parseTarget(target);
    if (platform) |p| cfg.platform = p;

    const name = cfg.backendName();
    const bp = cfg.effectiveBackendPackage();

    var desc: Description = .{
        .target = target,
        .target_dir = try arena.print(".labelle/{s}", .{try targetDirName(arena, cfg, target)}),
        .backend = .{
            .name = name,
            .id = null,
            .repo = if (bp) |b| b.repo else null,
            .version = if (bp) |b| b.version else null,
            .local_path = null,
        },
        .package_dir = null,
        .asset_format = if (platform) |p| cfg.asset_compression.formatFor(p) else .png,
        .supported = true,
        .reason = null,
        .capabilities_source = .unknown,
    };

    // Package location: pure path math, no fetch. A repo/version the host
    // cannot name as a path (a `git+https:` spelling on Windows, #782) is
    // refused by the resolver before any probe; it is reported like any
    // other inaccessible package directory, with the resolver's own message.
    const resolved: ?[]const u8 = backend_registry.resolveBackendPackage(arena, cfg, project_dir) catch |err| switch (err) {
        error.UnusableCachePath => null,
        else => return err,
    };
    const pkg_dir = resolved orelse "";
    const state: PackageState = if (resolved) |p| packageState(opts.access, p) else .{ .inaccessible = error.UnusableCachePath };
    const installed = state == .installed;
    if (installed) desc.package_dir = pkg_dir;
    if (bp) |b| {
        if (b.isLocal()) desc.backend.local_path = pkg_dir;
    }
    if (state == .inaccessible) desc.package_access_error = @errorName(state.inaccessible);

    if (platform == null) {
        if (installed) {
            // Still read the installed manifest, for the id and the source;
            // only the verdict is moot (no platform to judge it against).
            var probe = cfg;
            probe.platform = .desktop;
            const v = try provider_contracts.checkProvider(arena, probe, project_dir, .{ .emit_warnings = false });
            if (v.manifest_loaded) desc.capabilities_source = .manifest;
            desc.backend.id = v.id;
        } else if (state == .missing and bp != null) {
            if (builtinSnapshot(bp.?) != null) {
                desc.capabilities_source = .builtin;
                desc.backend.id = try arena.print("labelle.{s}", .{name});
            }
        }
        desc.supported = false;
        // A removed target (`ios`, #951) gets the same reason `generate`
        // gives, not a bare "has no target".
        desc.reason = if (removed_targets.lookup(target)) |r|
            try removed_targets.message(arena, r)
        else
            try arena.print("backend '{s}' has no target '{s}': this assembler generates for{s}", .{ name, target, target_list });
        return desc;
    }

    if (installed) {
        // THE check `generate` runs before codegen (manifest requirement,
        // version floors, v2 parse, lifecycle privilege, identity, id
        // collision, capabilities, platform entry, callback rule). A problem
        // there is exactly a `generate` failure, reported as the reason.
        const v = try provider_contracts.checkProvider(arena, cfg, project_dir, .{ .emit_warnings = false });
        if (v.manifest_loaded) desc.capabilities_source = .manifest;
        desc.backend.id = v.id;
        if (v.problem) |prob| {
            desc.supported = false;
            desc.reason = prob.message;
        }
        return desc;
    }

    if (state == .inaccessible) {
        // Not "not installed": the directory could not be checked at all.
        // Report it rather than fall back to the snapshot and answer
        // "supported" for a package describe never saw (#777).
        desc.supported = false;
        desc.reason = if (resolved == null) blk: {
            const why = if (bp) |b| try path_key.problem(arena, @import("builtin").target.os.tag, b.repo, b.version) else null;
            break :blk try arena.print("labelle-assembler: {s}", .{why orelse "the backend package cannot be used as a cache path on this system"});
        } else try arena.print("labelle-assembler: cannot access backend package directory '{s}': {s}", .{ pkg_dir, @errorName(state.inaccessible) });
        return desc;
    }

    // Not installed: only the config-only checks can run. Version floors
    // are one; capabilities come from the first-party snapshot, judged by
    // the same `capabilities.missingMessage` generate uses.
    if (try provider_contracts.floorProblem(arena, cfg, false, null)) |prob| {
        desc.supported = false;
        desc.reason = prob.message;
    }
    const b = bp orelse return desc;
    const snap = builtinSnapshot(b) orelse return desc;
    desc.capabilities_source = .builtin;
    // A first-party provider's id is derivable without its manifest
    // (`validateProviderIdentity`: "a built-in derives labelle.<name>").
    desc.backend.id = try arena.print("labelle.{s}", .{name});
    if (!desc.supported) return desc;
    const required = try capabilities.requiredCapabilities(arena, cfg);
    if (try capabilities.missingMessage(arena, required, snap.capabilities, desc.backend.id.?)) |msg| {
        desc.supported = false;
        desc.reason = msg;
    }
    return desc;
}

/// The machine form. Key order is fixed: `schema`, `target`, `target_dir`,
/// `backend`, then `package_dir` (only when installed), `asset_format`,
/// `supported`, `reason` (only when unsupported), `capabilities_source`.
/// `backend`'s five keys are always present; unknown values are `null`.
pub fn writeJson(w: *std.Io.Writer, d: Description) !void {
    var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
    try s.beginObject();
    try s.objectField("schema");
    try s.write(SCHEMA);
    try s.objectField("target");
    try s.write(d.target);
    try s.objectField("target_dir");
    try s.write(d.target_dir);
    try s.objectField("backend");
    try s.write(d.backend);
    if (d.package_dir) |pd| {
        try s.objectField("package_dir");
        try s.write(pd);
    }
    try s.objectField("asset_format");
    try s.write(@tagName(d.asset_format));
    try s.objectField("supported");
    try s.write(d.supported);
    if (d.reason) |r| {
        try s.objectField("reason");
        try s.write(r);
    }
    try s.objectField("capabilities_source");
    try s.write(@tagName(d.capabilities_source));
    try s.endObject();
    try w.writeAll("\n");
}

/// The human form.
pub fn writeText(w: *std.Io.Writer, d: Description) !void {
    try w.print("target        {s}\n", .{d.target});
    try w.print("target dir    {s}\n", .{d.target_dir});
    try w.print("backend       {s}", .{d.backend.name});
    if (d.backend.id) |id| try w.print(" ({s})", .{id});
    try w.writeAll("\n");
    if (d.backend.repo) |r| try w.print("  repo        {s}\n", .{r});
    if (d.backend.version) |v| try w.print("  version     {s}\n", .{v});
    if (d.backend.local_path) |l| try w.print("  local path  {s}\n", .{l});
    if (d.package_dir) |pd| {
        try w.print("  installed   {s}\n", .{pd});
    } else if (d.package_access_error) |e| {
        try w.print("  installed   unknown ({s})\n", .{e});
    } else {
        try w.writeAll("  installed   no\n");
    }
    try w.print("asset format  {s}\n", .{@tagName(d.asset_format)});
    if (d.supported) {
        try w.writeAll("supported     yes");
    } else {
        try w.writeAll("supported     NO");
    }
    switch (d.capabilities_source) {
        .manifest => try w.writeAll(" (from the installed manifest)\n"),
        .builtin => try w.writeAll(" (from the first-party manifest snapshot; package not installed)\n"),
        // The wording follows `package_dir` (#777): an installed package
        // whose v2 manifest is missing or unreadable is NOT "not installed".
        .unknown => if (d.package_dir != null)
            try w.writeAll(" (unverified: installed package has no readable v2 manifest)\n")
        else if (d.package_access_error != null)
            try w.writeAll(" (unverified: package directory not accessible)\n")
        else
            try w.writeAll(" (unverified: package not installed)\n"),
    }
    if (d.reason) |r| try w.print("  reason      {s}\n", .{r});
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const cache_env = @import("cache/env.zig");

/// A throwaway project dir + an empty (nonexistent) cache root, so nothing
/// resolves to the developer's real `~/.labelle`.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    dir: []const u8,
    home: []const u8,

    fn init() !Fixture {
        var f: Fixture = .{
            .tmp = testing.tmpDir(.{}),
            .arena_state = std.heap.ArenaAllocator.init(testing.allocator),
            .dir = undefined,
            .home = undefined,
        };
        const a = f.arena_state.allocator();
        f.dir = try f.tmp.dir.realPathFileAlloc(testing.io, ".", a);
        f.home = try std.fs.path.join(a, &.{ f.dir, "asm-471-home" });
        cache_env.setCacheRootForTesting(f.home);
        return f;
    }

    fn deinit(f: *Fixture) void {
        cache_env.setCacheRootForTesting(null);
        f.arena_state.deinit();
        f.tmp.cleanup();
    }

    fn arena(f: *Fixture) std.mem.Allocator {
        return f.arena_state.allocator();
    }

    fn parse(f: *Fixture, source: []const u8) !ProjectConfig {
        const z = try f.arena().dupeSentinel(u8, source, 0);
        return @import("plugin_params.zig").parseProjectConfig(f.arena(), z);
    }

    /// Install a fake package with `manifest` at `<home>/packages/<sub>`.
    fn installPackage(f: *Fixture, sub: []const u8, manifest: []const u8) !void {
        try f.installFile(sub, manifest_v2.V2_MANIFEST_NAME, manifest);
    }

    /// Create `<home>/packages/<sub>` and, unless `file_name` is null, one
    /// file in it.
    fn installFile(f: *Fixture, sub: []const u8, file_name: ?[]const u8, data: []const u8) !void {
        const rel = try std.fs.path.join(f.arena(), &.{ "asm-471-home", "packages", sub });
        try f.tmp.dir.createDirPath(testing.io, rel);
        const name = file_name orelse return;
        const file = try std.fs.path.join(f.arena(), &.{ rel, name });
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = file, .data = data });
        if (std.mem.eql(u8, name, manifest_v2.V2_MANIFEST_NAME)) try writeTemplates(f.tmp.dir, rel);
    }
};

test "describe: .backend shorthand resolves through builtinProvider" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .wgpu }");
    const d = try describe(f.arena(), cfg, f.dir, "desktop");
    try testing.expectEqualStrings(".labelle/wgpu_desktop", d.target_dir);
    try testing.expectEqualStrings("wgpu", d.backend.name);
    try testing.expectEqualStrings("labelle.wgpu", d.backend.id.?);
    try testing.expectEqualStrings("github.com/labelle-toolkit/labelle-wgpu", d.backend.repo.?);
    try testing.expectEqualStrings(ProjectConfig.builtinProvider(.wgpu).?.version, d.backend.version.?);
    try testing.expect(d.backend.local_path == null);
    try testing.expect(d.package_dir == null);
    try testing.expect(d.supported);
    try testing.expectEqual(CapabilitySource.builtin, d.capabilities_source);
}

test "describe: no .backend at all resolves to default_backend (bgfx)" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\" }");
    const d = try describe(f.arena(), cfg, f.dir, "desktop");
    try testing.expectEqualStrings(".labelle/bgfx_desktop", d.target_dir);
    try testing.expectEqualStrings("bgfx", d.backend.name);
}

test "describe: an explicit .backend_package wins, and a local package reports local_path + package_dir from its manifest" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(testing.io, "vendor/bgfx");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "vendor/bgfx/" ++ manifest_v2.V2_MANIFEST_NAME, .data = test_manifest_desktop_android });
    try writeTemplates(f.tmp.dir, "vendor/bgfx");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "vendor/bgfx/backend.hook.zig", .data = "" });
    const cfg = try f.parse(
        \\.{ .name = "g", .backend = .bgfx,
        \\   .backend_package = .{ .name = "bgfx", .repo = "local:vendor/bgfx", .version = "0.99.0" } }
    );
    const d = try describe(f.arena(), cfg, f.dir, "android");
    const expected = try std.fs.path.join(f.arena(), &.{ f.dir, "vendor", "bgfx" });
    try testing.expectEqualStrings(".labelle/bgfx_android", d.target_dir);
    try testing.expectEqualStrings("local:vendor/bgfx", d.backend.repo.?);
    try testing.expectEqualStrings("0.99.0", d.backend.version.?);
    try testing.expectEqualStrings(expected, d.backend.local_path.?);
    try testing.expectEqualStrings(expected, d.package_dir.?);
    try testing.expectEqualStrings("labelle.bgfx", d.backend.id.?);
    try testing.expectEqual(CapabilitySource.manifest, d.capabilities_source);
    try testing.expect(d.supported);

    // The same manifest cannot do wasm, so describe says unsupported.
    const w = try describe(f.arena(), cfg, f.dir, "wasm");
    try testing.expect(!w.supported);
    // generate's order: capability negotiation runs before the platform
    // entry, and this manifest declares no `.wasm` capability either.
    try testing.expect(std.mem.indexOf(u8, w.reason.?, "does not support capability 'wasm'") != null);
}

test "describe: a third-party .backend_package with no .backend names the target dir after the package (RFC #471 finding 4)" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(
        \\.{ .name = "g", .backend_package = .{ .name = "acme", .repo = "github.com/acme/labelle-acme", .version = "1.0.0" } }
    );
    const d = try describe(f.arena(), cfg, f.dir, "desktop");
    try testing.expectEqualStrings(".labelle/acme_desktop", d.target_dir);
    try testing.expectEqualStrings("acme", d.backend.name);
    try testing.expect(d.backend.id == null);
    // Not installed and not first-party: unverifiable, so not refused.
    try testing.expectEqual(CapabilitySource.unknown, d.capabilities_source);
    try testing.expect(d.supported);
    try testing.expect(d.package_dir == null);

    // Once installed, its manifest answers — and the dir name still matches
    // what `generate` would create.
    try f.installPackage("plugins/github.com/acme/labelle-acme/1.0.0", test_manifest_acme);
    const i = try describe(f.arena(), cfg, f.dir, "desktop");
    try testing.expectEqualStrings("acme.acme", i.backend.id.?);
    try testing.expect(i.package_dir != null);
    try testing.expectEqual(CapabilitySource.manifest, i.capabilities_source);
    try testing.expect(i.supported);
    const gen_name = try f.arena().print("{s}_{s}", .{ cfg.backendName(), @tagName(config.Platform.desktop) });
    try testing.expectEqualStrings(i.target_dir[".labelle/".len..], gen_name);
}

test "describe: an unsupported pair (wgpu + android) is supported=false with a reason" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .wgpu }");
    const d = try describe(f.arena(), cfg, f.dir, "android");
    try testing.expect(!d.supported);
    // `capabilities.validate`'s own diagnostic: the message generate prints.
    try testing.expectEqualStrings(
        "labelle-assembler: backend provider 'labelle.wgpu' does not support capability 'android' required by this project.\n  Choose a provider that advertises 'android', or remove the requirement.\nlabelle-assembler: backend provider 'labelle.wgpu' does not support capability 'surface_loss' required by this project.\n  Choose a provider that advertises 'surface_loss', or remove the requirement.",
        d.reason.?,
    );
    // The same backend is fine on wasm.
    const w = try describe(f.arena(), cfg, f.dir, "wasm");
    try testing.expect(w.supported);
    try testing.expect(w.reason == null);
}

test "describe: the removed ios target is unsupported with the removal reason (#951)" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .bgfx }");
    const d = try describe(f.arena(), cfg, f.dir, "ios");
    try testing.expect(!d.supported);
    try testing.expectEqualStrings(
        "labelle-assembler: the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm.",
        d.reason.?,
    );
    // The accepted target list no longer offers it.
    try testing.expect(std.mem.indexOf(u8, target_list, "ios") == null);
}

test "describe: an unknown target is unsupported and names the backend and the target" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .bgfx }");
    const d = try describe(f.arena(), cfg, f.dir, "switch");
    try testing.expect(!d.supported);
    try testing.expectEqualStrings(".labelle/bgfx_switch", d.target_dir);
    try testing.expect(std.mem.indexOf(u8, d.reason.?, "backend 'bgfx' has no target 'switch'") != null);
}

test "describe: asset_format follows asset_compression per target" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .bgfx, .asset_compression = .{ .android = .astc, .web = .astc } }");
    try testing.expectEqual(config.AssetFormat.astc, (try describe(f.arena(), cfg, f.dir, "android")).asset_format);
    try testing.expectEqual(config.AssetFormat.astc, (try describe(f.arena(), cfg, f.dir, "wasm")).asset_format);
    try testing.expectEqual(config.AssetFormat.png, (try describe(f.arena(), cfg, f.dir, "desktop")).asset_format);
}

test "describe: offline — nothing is fetched or written to the cache" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .bgfx }");
    for ([_][]const u8{ "desktop", "android", "wasm", "ios", "switch" }) |t| {
        const d = try describe(f.arena(), cfg, f.dir, t);
        try testing.expect(d.package_dir == null);
    }
    // The cache root was never created: no fetch landed, no marker written.
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "asm-471-home", .{}));
    // And the project dir holds no generated output.
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, ".labelle", .{}));
}

test "describe: JSON shape (golden)" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .wgpu, .asset_compression = .{ .android = .astc } }");
    const d = try describe(f.arena(), cfg, f.dir, "android");
    var out: std.Io.Writer.Allocating = .init(f.arena());
    try writeJson(&out.writer, d);
    const golden =
        \\{
        \\  "schema": "labelle.describe/v1",
        \\  "target": "android",
        \\  "target_dir": ".labelle/wgpu_android",
        \\  "backend": {
        \\    "name": "wgpu",
        \\    "id": "labelle.wgpu",
        \\    "repo": "github.com/labelle-toolkit/labelle-wgpu",
        \\    "version": "0.9.0",
        \\    "local_path": null
        \\  },
        \\  "asset_format": "astc",
        \\  "supported": false,
        \\  "reason": "labelle-assembler: backend provider 'labelle.wgpu' does not support capability 'android' required by this project.\n  Choose a provider that advertises 'android', or remove the requirement.\nlabelle-assembler: backend provider 'labelle.wgpu' does not support capability 'surface_loss' required by this project.\n  Choose a provider that advertises 'surface_loss', or remove the requirement.",
        \\  "capabilities_source": "builtin"
        \\}
        \\
    ;
    try testing.expectEqualStrings(golden, out.written());

    // And the installed, supported form carries `package_dir` and no `reason`.
    try f.installPackage("plugins/github.com/labelle-toolkit/labelle-wgpu/0.9.0", try manifestV2(f.arena(), "labelle.wgpu", ".screenshots", loop_desktop));
    const i = try describe(f.arena(), cfg, f.dir, "desktop");
    var out2: std.Io.Writer.Allocating = .init(f.arena());
    try writeJson(&out2.writer, i);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, f.arena(), out2.written(), .{});
    const obj = parsed.object;
    try testing.expect(obj.get("package_dir") != null);
    try testing.expect(obj.get("reason") == null);
    try testing.expect(obj.get("supported").?.bool);
    try testing.expectEqualStrings("manifest", obj.get("capabilities_source").?.string);
}

test "describe: builtin snapshots track builtinProvider's default versions" {
    // Bumping a `builtinProvider` default without re-snapshotting that
    // version's `.capabilities` here would make `describe` answer for a
    // version nobody installs. Every Backend tag must have a snapshot, at
    // exactly the default version.
    inline for (@typeInfo(config.Backend).@"enum".field_names, @typeInfo(config.Backend).@"enum".field_values) |field_name, field_value| {
        const tag: config.Backend = @fromBackingInt(field_value);
        const official = ProjectConfig.builtinProvider(tag).?;
        const snap = builtinSnapshot(official) orelse {
            std.debug.print("no describe snapshot for builtin '{s}' at {s}\n", .{ field_name, official.version });
            return error.TestExpectedSnapshot;
        };
        try testing.expectEqual(tag, snap.backend);
    }
}

test "describe: human output" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .wgpu }");
    const d = try describe(f.arena(), cfg, f.dir, "android");
    var out: std.Io.Writer.Allocating = .init(f.arena());
    try writeText(&out.writer, d);
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "target dir    .labelle/wgpu_android\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "backend       wgpu (labelle.wgpu)\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "supported     NO") != null);
    try testing.expect(std.mem.indexOf(u8, text, "reason      labelle-assembler: backend provider 'labelle.wgpu'") != null);
}

/// The entry templates the fixture manifests name, so a supported case
/// passes generate's template check.
fn writeTemplates(dir: std.Io.Dir, pkg_rel: []const u8) !void {
    var buf: [512]u8 = undefined;
    for ([_][]const u8{ "t/d.txt", "t/a.txt", "t/w.txt", "templates/desktop.txt", "templates/android.txt" }) |t| {
        const path = try std.mem.print(&buf, "{s}/{s}", .{ pkg_rel, t });
        try dir.createDirPath(testing.io, std.fs.path.dirname(path).?);
        try dir.writeFile(testing.io, .{ .sub_path = path, .data = "" });
    }
}

/// A v2 manifest for the fixtures. `id` null omits `.id`; `platforms` is
/// the `.platforms` body.
fn manifestV2(a: std.mem.Allocator, id: ?[]const u8, caps: []const u8, platforms: []const u8) ![]const u8 {
    const id_line = if (id) |i| try a.print("    .id = \"{s}\",\n", .{i}) else "";
    return a.print(
        \\.{{
        \\    .manifest_version = 2,
        \\    .dir_name = "x",
        \\    .dep_name = "labelle_x",
        \\{s}    .capabilities = .{{ {s} }},
        \\    .modules = .{{}},
        \\    .platforms = .{{ {s} }},
        \\}}
    , .{ id_line, caps, platforms });
}

const loop_desktop = ".desktop = .{ .entry = \"t/d.txt\", .loop_style = .loop, .target = .native, .package = .binary },";
const callback_desktop = ".desktop = .{ .entry = \"t/d.txt\", .loop_style = .callback, .target = .native, .package = .binary },";
const callback_desktop_declared = ".desktop = .{ .entry = \"t/d.txt\", .loop_style = .callback, .target = .native, .package = .binary, .lifecycle = .{ .runner_module_var = true } },";
const privileged_desktop = ".desktop = .{ .entry = \"t/d.txt\", .loop_style = .callback, .target = .native, .package = .binary, .lifecycle = .{ .android_register = .bgfx_shell } },";
const loop_android = ".android = .{ .entry = \"t/a.txt\", .loop_style = .loop, .target = .resolved, .package = .{ .apk = .{} } },";
/// The wasm entry bgfx ships (callback loop, static triple, emsdk root dep).
const callback_wasm = ".wasm = .{ .entry = \"t/w.txt\", .loop_style = .callback, .target = .{ .triple = \"wasm32-emscripten\" }, .root_build_deps = .{ .{ .name = \"emsdk\", .resolution = .builtin } }, .package = .{ .web = .{ .shell = null } } },";

const acme_cfg = ".{ .name = \"g\", .y_axis = .up, .backend_package = .{ .name = \"acme\", .repo = \"github.com/acme/labelle-acme\", .version = \"1.0.0\" } }";
const acme_dir = "plugins/github.com/acme/labelle-acme/1.0.0";
const wgpu_cfg = ".{ .name = \"g\", .y_axis = .up, .backend = .wgpu }";
const wgpu_dir = "plugins/github.com/labelle-toolkit/labelle-wgpu/" ++ ProjectConfig.builtinProvider(.wgpu).?.version;
const bgfx_dir = "plugins/github.com/labelle-toolkit/labelle-bgfx/" ++ ProjectConfig.builtinProvider(.bgfx).?.version;

fn caseManifest(a: std.mem.Allocator, c: Case) ![]const u8 {
    if (c.raw) |r| {
        if (!std.mem.eql(u8, r, "BUILD_HOOK")) return r;
        const base = try manifestV2(a, "acme.acme", ".screenshots", loop_desktop);
        // Splice `.build_hook` in before the closing brace.
        return a.print("{s}    .build_hook = \"backend.hook.zig\",\n}}", .{base[0 .. base.len - 1]});
    }
    const base = try manifestV2(a, c.id, c.caps, c.platforms);
    if (!c.hook) return base;
    return a.print("{s}    .build_hook = \"backend.hook.zig\",\n}}", .{base[0 .. base.len - 1]});
}

/// Install a case's package: its manifest (plus templates) and, when the
/// case declares one, an empty build hook file.
fn installCase(f: *Fixture, c: Case) !void {
    try f.installFile(c.pkg, c.file, try caseManifest(f.arena(), c));
    if (c.hook) try f.installFile(c.pkg, "backend.hook.zig", "");
}

/// One row of the describe ↔ generate agreement table.
const Case = struct {
    name: []const u8,
    cfg: [:0]const u8,
    target: []const u8 = "desktop",
    /// Package dir under the cache's `packages/`.
    pkg: []const u8,
    /// File to write there (null: an empty package dir).
    file: ?[]const u8 = manifest_v2.V2_MANIFEST_NAME,
    /// The manifest: `id`, capabilities and platforms, or `raw` verbatim.
    id: ?[]const u8 = null,
    caps: []const u8 = ".screenshots, .android",
    platforms: []const u8 = loop_desktop,
    raw: ?[]const u8 = null,
    /// Declare `.build_hook` and ship the hook file (a non-desktop entry
    /// needs one).
    hook: bool = false,
    /// The error generate fails with, or null when it passes every check.
    expect: ?[]const u8,
    /// The `backend.id` describe reports (checked whenever set, supported
    /// or not).
    expect_id: ?[]const u8 = null,
};

const ios_v2_manifest = ".{ .manifest_version = 2, .dir_name = \"x\", .dep_name = \"labelle_x\", .id = \"acme.acme\", .capabilities = .{ .screenshots }, .modules = .{}, .frameworks = .{ .ios = .{ \"UIKit\" } }, .platforms = .{ " ++ loop_desktop ++ " } }";
const ios_legacy_manifest = ".{ .id = \"acme.acme\", .capabilities = .{ .screenshots, .ios } }";

/// A project pinning a backend release from before labelle-gamepad (#954):
/// labelle-wgpu 0.8.1, whose manifest (abridged from the real one) still
/// declares `.gamepad_polling` and the `gamepad_enabled`/`gamepad_hidapi`
/// dep-option value sources this assembler removed.
const wgpu_081_cfg = ".{ .name = \"g\", .y_axis = .up, .backend = .wgpu, .backend_package = .{ .name = \"wgpu\", .repo = \"github.com/labelle-toolkit/labelle-wgpu\", .version = \"0.8.1\" } }";
const wgpu_081_dir = "plugins/github.com/labelle-toolkit/labelle-wgpu/0.8.1";
const wgpu_081_manifest = ".{ .manifest_version = 2, .dir_name = \"wgpu\", .dep_name = \"labelle_wgpu\", .id = \"labelle.wgpu\", " ++
    ".capabilities = .{ .compressed_textures, .gamepad_polling, .screenshots, .audio_ogg, .fonts, .wasm }, .modules = .{}, " ++
    ".platforms = .{ .desktop = .{ .entry = \"t/d.txt\", .loop_style = .loop, .target = .native, .package = .binary, " ++
    ".dep_options = .{ .{ .name = \"gamepad_enabled\", .value = .gamepad_enabled }, .{ .name = \"gamepad_hidapi\", .value = .gamepad_hidapi } } } } }";
const wgpu_081_legacy_manifest = ".{ .id = \"labelle.wgpu\", .capabilities = .{ .compressed_textures, .gamepad_polling } }";

const cases = [_]Case{
    .{ .name = "happy: loop backend with its id", .cfg = wgpu_cfg, .pkg = wgpu_dir, .id = "labelle.wgpu", .expect = null, .expect_id = "labelle.wgpu" },
    .{ .name = "happy: built-in without .id derives labelle.<name>", .cfg = wgpu_cfg, .pkg = wgpu_dir, .expect = null, .expect_id = "labelle.wgpu" },
    .{ .name = "happy: third-party with a vendor id", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .expect = null, .expect_id = "acme.acme" },
    .{ .name = "happy: declared callback lifecycle", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = callback_desktop_declared, .expect = null, .expect_id = "acme.acme" },
    .{ .name = "happy: an android entry + capability", .cfg = acme_cfg, .target = "android", .pkg = acme_dir, .id = "acme.acme", .caps = ".android, .surface_loss", .platforms = loop_android, .hook = true, .expect = null, .expect_id = "acme.acme" },
    .{ .name = "android entry without a build hook", .cfg = acme_cfg, .target = "android", .pkg = acme_dir, .id = "acme.acme", .caps = ".android, .surface_loss", .platforms = loop_android, .expect = "V2PlatformNeedsBuildHook", .expect_id = "acme.acme" },
    // wgpu on the web: decided by its manifest alone, like bgfx.
    .{ .name = "happy: wgpu on wasm with the web contract", .cfg = wgpu_cfg, .target = "wasm", .pkg = wgpu_dir, .id = "labelle.wgpu", .caps = ".compressed_textures, .wasm", .platforms = loop_desktop ++ callback_wasm, .hook = true, .expect = null, .expect_id = "labelle.wgpu" },
    .{ .name = "wgpu on wasm, manifest without .wasm (as released)", .cfg = wgpu_cfg, .target = "wasm", .pkg = wgpu_dir, .id = "labelle.wgpu", .caps = ".compressed_textures", .expect = "UnsupportedCapability", .expect_id = "labelle.wgpu" },
    .{ .name = "wgpu wasm entry without a build hook", .cfg = wgpu_cfg, .target = "wasm", .pkg = wgpu_dir, .id = "labelle.wgpu", .caps = ".compressed_textures, .wasm", .platforms = loop_desktop ++ callback_wasm, .expect = "V2PlatformNeedsBuildHook", .expect_id = "labelle.wgpu" },
    .{ .name = "wgpu declares .wasm but no wasm entry", .cfg = wgpu_cfg, .target = "wasm", .pkg = wgpu_dir, .id = "labelle.wgpu", .caps = ".compressed_textures, .wasm", .expect = "V2PlatformUnsupported", .expect_id = "labelle.wgpu" },
    .{ .name = "no manifest at all", .cfg = acme_cfg, .pkg = acme_dir, .file = null, .expect = "ExternalBackendNeedsManifest" },
    .{ .name = "legacy-only manifest", .cfg = acme_cfg, .pkg = acme_dir, .file = manifest_splice.LEGACY_MANIFEST_NAME, .raw = ".{ .id = \"acme.acme\", .capabilities = .{ .screenshots } }", .expect = "ExternalBackendNeedsManifest" },
    .{ .name = "unparseable v2 manifest", .cfg = acme_cfg, .pkg = acme_dir, .raw = ".{ .manifest_version = 2, .dir_name = }", .expect = "BackendManifestParseError" },
    .{ .name = "reserved namespace", .cfg = acme_cfg, .pkg = acme_dir, .id = "labelle.bgfx", .expect = "ReservedProviderNamespace" },
    .{ .name = "shorthand id drift", .cfg = wgpu_cfg, .pkg = wgpu_dir, .id = "labelle.bgfx", .expect = "ProviderIdDrift" },
    .{ .name = "malformed id", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme", .expect = "MalformedProviderId" },
    .{ .name = "privileged lifecycle from a third party", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = privileged_desktop, .expect = "PrivilegedLifecycleRequiresReservedNamespace", .expect_id = "acme.acme" },
    .{ .name = "undeclared callback lifecycle", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = callback_desktop, .expect = "ExternalCallbackBackendUnsupported", .expect_id = "acme.acme" },
    .{ .name = "missing capability", .cfg = acme_cfg, .target = "android", .pkg = acme_dir, .id = "acme.acme", .caps = ".screenshots", .platforms = loop_android, .expect = "UnsupportedCapability", .expect_id = "acme.acme" },
    .{ .name = "missing platform entry", .cfg = acme_cfg, .target = "android", .pkg = acme_dir, .id = "acme.acme", .caps = ".android, .surface_loss", .expect = "V2PlatformUnsupported", .expect_id = "acme.acme" },
    .{ .name = "entry template missing", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = ".desktop = .{ .entry = \"t/missing.txt\", .loop_style = .loop, .target = .native, .package = .binary },", .expect = "TemplateNotFound", .expect_id = "acme.acme" },
    .{ .name = "unknown builtin root build dep", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = ".desktop = .{ .entry = \"t/d.txt\", .loop_style = .loop, .target = .native, .package = .binary, .root_build_deps = .{ .{ .name = \"ndk\", .resolution = .builtin } } },", .expect = "UnknownBuiltinRootDep", .expect_id = "acme.acme" },
    .{ .name = "declared build hook missing", .cfg = acme_cfg, .pkg = acme_dir, .raw = "BUILD_HOOK", .expect = "FileNotFound", .expect_id = "acme.acme" },
    .{ .name = "version floor (bgfx 0.30.0 on core 1.32.0)", .cfg = ".{ .name = \"g\", .y_axis = .up, .backend = .bgfx, .core_version = \"1.32.0\", .engine_version = \"2.12.2\", .gfx_version = \"1.30.1\" }", .pkg = bgfx_dir, .id = "labelle.bgfx", .expect = "VersionFloorViolation", .expect_id = "labelle.bgfx" },
    // The removed ios target (#951), in a v2 manifest and in a legacy-only
    // identity manifest: a named error, not a silent drop or a bare parse error.
    .{ .name = "v2 manifest still declares ios", .cfg = acme_cfg, .pkg = acme_dir, .raw = ios_v2_manifest, .expect = "BackendManifestDeclaresRemovedTarget" },
    .{ .name = "legacy-only manifest declares the ios capability", .cfg = acme_cfg, .pkg = acme_dir, .file = manifest_splice.LEGACY_MANIFEST_NAME, .raw = ios_legacy_manifest, .expect = "BackendManifestDeclaresRemovedTarget" },
    // A pinned backend release from before labelle-gamepad (#954): a named
    // error with the first gamepad-free release, not a bare ZON parse error.
    .{ .name = "pinned wgpu 0.8.1 predates labelle-gamepad (v2)", .cfg = wgpu_081_cfg, .pkg = wgpu_081_dir, .raw = wgpu_081_manifest, .expect = "BackendManifestPredatesGamepadPlugin" },
    .{ .name = "pinned wgpu 0.8.1 predates labelle-gamepad (legacy-only)", .cfg = wgpu_081_cfg, .pkg = wgpu_081_dir, .file = manifest_splice.LEGACY_MANIFEST_NAME, .raw = wgpu_081_legacy_manifest, .expect = "BackendManifestPredatesGamepadPlugin" },
    .{ .name = "entry template is a directory", .cfg = acme_cfg, .pkg = acme_dir, .id = "acme.acme", .platforms = ".desktop = .{ .entry = \"t\", .loop_style = .loop, .target = .native, .package = .binary },", .expect = "TemplateNotFound", .expect_id = "acme.acme" },
};

test "describe: agrees with generate's provider check on every case (supported/reason = generate's outcome)" {
    for (cases) |c| {
        var f = try Fixture.init();
        defer f.deinit();
        const a = f.arena();
        try installCase(&f, c);
        var cfg = try f.parse(c.cfg);

        const d = try describeWith(a, cfg, f.dir, c.target, .{});
        // The check `generate` runs, on the same config, normalized the way
        // `generate` normalizes it.
        cfg.platform = parseTarget(c.target).?;
        const v = try provider_contracts.checkProvider(a, cfg, f.dir, .{ .emit_warnings = false });

        errdefer std.debug.print("case '{s}': supported={} reason={?s}\n", .{ c.name, d.supported, d.reason });
        if (c.expect_id) |want_id| try testing.expectEqualStrings(want_id, d.backend.id.?);
        if (c.expect) |want| {
            const p = v.problem orelse return error.TestExpectedProblem;
            try testing.expectEqualStrings(want, @errorName(p.err));
            try testing.expect(!d.supported);
            try testing.expectEqualStrings(p.message, d.reason.?);
            try testing.expect(d.backend.id == null or !std.mem.eql(u8, want, "ReservedProviderNamespace"));
        } else {
            try testing.expect(v.problem == null);
            try testing.expect(d.supported);
            try testing.expect(d.reason == null);
            try testing.expect(d.backend.id != null);
            try testing.expectEqual(CapabilitySource.manifest, d.capabilities_source);
        }
        // A manifest that was not parsed never reads as the capability source.
        if (!v.manifest_loaded) try testing.expect(d.capabilities_source != .manifest);
    }
}

test "describe: a backend manifest that declares ios gets the exact removal message, v2 and legacy (#951)" {
    const rows = [_]struct { file: []const u8, raw: []const u8 }{
        .{ .file = manifest_v2.V2_MANIFEST_NAME, .raw = ios_v2_manifest },
        .{ .file = manifest_splice.LEGACY_MANIFEST_NAME, .raw = ios_legacy_manifest },
    };
    for (rows) |row| {
        var f = try Fixture.init();
        defer f.deinit();
        const a = f.arena();
        try f.installFile(acme_dir, row.file, row.raw);
        const cfg = try f.parse(acme_cfg);
        const d = try describeWith(a, cfg, f.dir, "desktop", .{});
        try testing.expect(!d.supported);
        const pkg_dir = try backend_registry.resolveBackendPackage(a, cfg, f.dir);
        const want = try a.print(
            "labelle-assembler: backend 'acme': {s} at '{s}' still declares the removed 'ios' target " ++
                "(labelle-ios is archived; labelle-assembler#951). Remove its ios entries " ++
                "(`.platforms.ios`, `.frameworks.ios`, `.system_libs.ios`, the `.ios` capability).",
            .{ row.file, pkg_dir },
        );
        try testing.expectEqualStrings(want, d.reason.?);
    }
}

test "describe: a pinned pre-labelle-gamepad backend names the first gamepad-free release (#954)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena();
    try f.installFile(wgpu_081_dir, manifest_v2.V2_MANIFEST_NAME, wgpu_081_manifest);
    const cfg = try f.parse(wgpu_081_cfg);
    const d = try describeWith(a, cfg, f.dir, "desktop", .{});
    try testing.expect(!d.supported);
    const reason = d.reason.?;
    try testing.expect(std.mem.indexOf(u8, reason, "backend 'wgpu'") != null);
    try testing.expect(std.mem.indexOf(u8, reason, "predates labelle-gamepad") != null);
    try testing.expect(std.mem.indexOf(u8, reason, "Pin labelle-wgpu >= 0.9.0") != null);
    try testing.expect(std.mem.indexOf(u8, reason, "BackendManifestParseError") == null);
}

test "describe: the failing cases fail the real generate with the same error" {
    const gen = @import("root.zig");
    for (cases) |c| {
        const want = c.expect orelse continue;
        var f = try Fixture.init();
        defer f.deinit();
        const a = f.arena();
        try installCase(&f, c);
        var cfg = try f.parse(c.cfg);
        cfg.platform = parseTarget(c.target).?;
        const out = try std.fs.path.join(a, &.{ f.dir, ".labelle" });
        errdefer std.debug.print("case '{s}'\n", .{c.name});
        if (gen.generate(testing.allocator, cfg, out, f.dir, .{})) |_| {
            return error.TestExpectedError;
        } else |err| {
            try testing.expectEqualStrings(want, @errorName(err));
        }
    }
}

test "describe: an installed .wgpu whose manifest has no .id reports the derived labelle.wgpu" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.installFile(wgpu_dir, manifest_v2.V2_MANIFEST_NAME, try manifestV2(f.arena(), null, ".screenshots", loop_desktop));
    const d = try describe(f.arena(), try f.parse(wgpu_cfg), f.dir, "desktop");
    try testing.expect(d.supported);
    try testing.expectEqual(CapabilitySource.manifest, d.capabilities_source);
    try testing.expectEqualStrings("labelle.wgpu", d.backend.id.?);
}

test "describe: an unknown target still reads the installed manifest for backend.id and capabilities_source" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.installFile(acme_dir, manifest_v2.V2_MANIFEST_NAME, try manifestV2(f.arena(), "acme.acme", ".screenshots", loop_desktop));
    const d = try describe(f.arena(), try f.parse(acme_cfg), f.dir, "xbox");
    try testing.expect(!d.supported);
    try testing.expect(std.mem.indexOf(u8, d.reason.?, "backend 'acme' has no target 'xbox'") != null);
    try testing.expectEqualStrings("acme.acme", d.backend.id.?);
    try testing.expectEqual(CapabilitySource.manifest, d.capabilities_source);
    try testing.expect(d.package_dir != null);
}

test "describe: an installed package dir with no manifest keeps capabilities_source unknown" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.installFile("plugins/github.com/labelle-toolkit/labelle-wgpu/0.9.0", null, "");
    const d = try describe(f.arena(), try f.parse(".{ .name = \"g\", .backend = .wgpu }"), f.dir, "desktop");
    try testing.expect(!d.supported);
    try testing.expectEqual(CapabilitySource.unknown, d.capabilities_source);
    try testing.expect(d.package_dir != null);
}

test "describe: installed-but-no-manifest human wording follows package_dir, not 'not installed' (#777)" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.installFile("plugins/github.com/labelle-toolkit/labelle-wgpu/0.9.0", null, "");
    const d = try describe(f.arena(), try f.parse(".{ .name = \"g\", .backend = .wgpu }"), f.dir, "desktop");
    try testing.expect(d.package_dir != null);
    try testing.expectEqual(CapabilitySource.unknown, d.capabilities_source);
    var out: std.Io.Writer.Allocating = .init(f.arena());
    try writeText(&out.writer, d);
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "(unverified: installed package has no readable v2 manifest)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "package not installed") == null);
    try testing.expect(std.mem.indexOf(u8, text, "installed   no") == null);

    // And the not-installed form keeps its own wording.
    const n = try describe(f.arena(), try f.parse(acme_cfg), f.dir, "desktop");
    var out2: std.Io.Writer.Allocating = .init(f.arena());
    try writeText(&out2.writer, n);
    try testing.expect(std.mem.indexOf(u8, out2.written(), "(unverified: package not installed)") != null);
    try testing.expect(std.mem.indexOf(u8, out2.written(), "installed   no\n") != null);
}

test "describe: the builtin snapshot uses the identity check's repo classification, not sameRemote (#777)" {
    const official = ProjectConfig.builtinProvider(.wgpu).?;
    // The mechanism: every spelling `sameRemote` folds to the official repo
    // but `repoIsOfficialOrLocal` rejects gets NO snapshot.
    inline for (.{
        "git+https://github.com/labelle-toolkit/labelle-wgpu",
        "git+https://github.com/labelle-toolkit/labelle-wgpu?ref=main",
        "http://github.com/labelle-toolkit/labelle-wgpu",
        "GITHUB.COM/labelle-toolkit/labelle-wgpu",
    }) |spelling| {
        try testing.expect(config.sameRemote(spelling, official.repo));
        try testing.expect(!backend_registry.repoIsOfficialOrLocal(spelling));
        try testing.expect(builtinSnapshot(.{ .name = official.name, .repo = spelling, .version = official.version }) == null);
    }
    // Spellings the identity check accepts still get it.
    inline for (.{
        "github.com/labelle-toolkit/labelle-wgpu",
        "https://github.com/labelle-toolkit/labelle-wgpu",
        "https://github.com/labelle-toolkit/labelle-wgpu.git",
    }) |spelling| {
        try testing.expect(builtinSnapshot(.{ .name = official.name, .repo = spelling, .version = official.version }) != null);
    }
    // Another labelle-toolkit repo under the same name is not this package.
    try testing.expect(builtinSnapshot(.{ .name = official.name, .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = official.version }) == null);
    // A local dev checkout is not the released manifest the snapshot records.
    try testing.expect(builtinSnapshot(.{ .name = official.name, .repo = "local:vendor/wgpu", .version = official.version }) == null);
}

test "describe: a git+https spelling of the official repo is not answered from the snapshot, and generate refuses it once installed (#777)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena();
    const v = ProjectConfig.builtinProvider(.wgpu).?.version;
    const src = try a.print(".{{ .name = \"g\", .y_axis = .up, .backend = .wgpu, .backend_package = .{{ .name = \"wgpu\", .repo = \"git+https://github.com/labelle-toolkit/labelle-wgpu\", .version = \"{s}\" }} }}", .{v});
    const cfg = try f.parse(src);

    // Not installed: previously `builtin` + supported (sameRemote accepted
    // the spelling); now unverified, exactly like any non-official repo.
    // The probe is injected so this half means the same on every OS; on
    // Windows the `:` makes the path unusable and the resolver refuses it
    // before any probe (#782, see describe_cache_path_test.zig).
    const d = try describeWith(a, cfg, f.dir, "desktop", .{ .access = accessFileNotFound });
    try testing.expect(d.package_dir == null);
    try testing.expectEqual(CapabilitySource.unknown, d.capabilities_source);
    try testing.expect(d.backend.id == null);

    // The installed half needs that path on disk — POSIX only (#782).
    if (@import("builtin").target.os.tag == .windows) return;

    // Installed with its real `labelle.wgpu` id: the identity check (the
    // classification the snapshot now shares) refuses it, and describe says so.
    const pkg = try backend_registry.resolveBackendPackage(a, cfg, f.dir);
    try std.Io.Dir.cwd().createDirPath(testing.io, pkg);
    const man = try manifestV2(a, "labelle.wgpu", ".screenshots", loop_desktop);
    const man_path = try std.fs.path.join(a, &.{ pkg, manifest_v2.V2_MANIFEST_NAME });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = man_path, .data = man });
    const i = try describe(a, cfg, f.dir, "desktop");
    try testing.expect(!i.supported);
    var probe = cfg;
    probe.platform = .desktop;
    const chk = try provider_contracts.checkProvider(a, probe, f.dir, .{ .emit_warnings = false });
    try testing.expectEqualStrings("ReservedProviderNamespace", @errorName(chk.problem.?.err));
    try testing.expectEqualStrings(chk.problem.?.message, i.reason.?);
}

fn accessPermissionDenied(_: []const u8) std.Io.Dir.AccessError!void {
    return error.PermissionDenied;
}

fn accessFileNotFound(_: []const u8) std.Io.Dir.AccessError!void {
    return error.FileNotFound;
}

test "describe: only FileNotFound selects the snapshot fallback; other access errors report unsupported with the error (#777)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena();
    const cfg = try f.parse(".{ .name = \"g\", .backend = .wgpu }");

    // Control: a missing dir (the injected FileNotFound) answers from the
    // snapshot — proving the injected probe is the one consulted.
    const m = try describeWith(a, cfg, f.dir, "desktop", .{ .access = accessFileNotFound });
    try testing.expect(m.supported);
    try testing.expectEqual(CapabilitySource.builtin, m.capabilities_source);

    // Permission denied: NOT "not installed".
    const d = try describeWith(a, cfg, f.dir, "desktop", .{ .access = accessPermissionDenied });
    try testing.expect(!d.supported);
    try testing.expectEqual(CapabilitySource.unknown, d.capabilities_source);
    try testing.expect(d.package_dir == null);
    try testing.expect(d.backend.id == null);
    try testing.expect(std.mem.indexOf(u8, d.reason.?, "cannot access backend package directory") != null);
    try testing.expect(std.mem.indexOf(u8, d.reason.?, "PermissionDenied") != null);
    try testing.expectEqualStrings("PermissionDenied", d.package_access_error.?);

    var out: std.Io.Writer.Allocating = .init(a);
    try writeText(&out.writer, d);
    try testing.expect(std.mem.indexOf(u8, out.written(), "installed   unknown (PermissionDenied)\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "(unverified: package directory not accessible)") != null);

    // The JSON carries it through `reason`; no `package_dir`.
    var js: std.Io.Writer.Allocating = .init(a);
    try writeJson(&js.writer, d);
    const obj = (try std.json.parseFromSliceLeaky(std.json.Value, a, js.written(), .{})).object;
    try testing.expect(obj.get("package_dir") == null);
    try testing.expect(!obj.get("supported").?.bool);
    try testing.expectEqualStrings("unknown", obj.get("capabilities_source").?.string);

    // An unknown target keeps its own reason, and still skips the snapshot.
    const u = try describeWith(a, cfg, f.dir, "xbox", .{ .access = accessPermissionDenied });
    try testing.expect(std.mem.indexOf(u8, u.reason.?, "has no target 'xbox'") != null);
    try testing.expectEqual(CapabilitySource.unknown, u.capabilities_source);
}

test "describe: packageState classifies access errors" {
    try testing.expect(packageState(accessFileNotFound, "x") == .missing);
    const pd = packageState(accessPermissionDenied, "x");
    try testing.expect(pd == .inaccessible);
    try testing.expectEqual(error.PermissionDenied, pd.inaccessible);
}

const test_manifest_desktop_android =
    \\.{
    \\    .manifest_version = 2,
    \\    .dir_name = "bgfx",
    \\    .dep_name = "labelle_bgfx",
    \\    .id = "labelle.bgfx",
    \\    .capabilities = .{ .android, .surface_loss, .screenshots },
    \\    .modules = .{},
    \\    .platforms = .{
    \\        .desktop = .{ .entry = "templates/desktop.txt", .loop_style = .loop, .target = .native, .package = .binary },
    \\        .android = .{ .entry = "templates/android.txt", .loop_style = .callback, .target = .resolved, .package = .{ .apk = .{} }, .lifecycle = .{} },
    \\    },
    \\    .build_hook = "backend.hook.zig",
    \\}
;

const test_manifest_acme =
    \\.{
    \\    .manifest_version = 2,
    \\    .dir_name = "acme",
    \\    .dep_name = "labelle_acme",
    \\    .id = "acme.acme",
    \\    .capabilities = .{ .screenshots },
    \\    .modules = .{},
    \\    .platforms = .{
    \\        .desktop = .{ .entry = "templates/desktop.txt", .loop_style = .loop, .target = .native, .package = .binary },
    \\    },
    \\}
;

test "describe: LABELLE_EDITOR_PREVIEW=1 on wasm reports generate's StudioRemoved message (#916)" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena();
    // The "happy: wgpu on wasm with the web contract" row: supported.
    try installCase(&f, .{ .name = "wgpu on wasm", .cfg = wgpu_cfg, .target = "wasm", .pkg = wgpu_dir, .id = "labelle.wgpu", .caps = ".compressed_textures, .wasm", .platforms = loop_desktop ++ callback_wasm, .hook = true, .expect = null });
    const cfg = try f.parse(wgpu_cfg);

    // Unset, or off: the provider verdict stands.
    const plain = try describeWith(a, cfg, f.dir, "wasm", .{});
    const off = try describeWith(a, cfg, f.dir, "wasm", .{ .editor_preview_env = "0" });
    try testing.expect(plain.supported);
    try testing.expect(off.supported);

    // On, for wasm: generate's message, whatever the provider says.
    const on = try describeWith(a, cfg, f.dir, "wasm", .{ .editor_preview_env = "1" });
    try testing.expect(!on.supported);
    try testing.expectEqualStrings(removed_studio.env_message, on.reason.?);
    try testing.expectError(error.StudioRemoved, removed_studio.checkEnv(true, "1"));

    // Off wasm the variable is ignored, as generate ignores it.
    const desktop = try describeWith(a, cfg, f.dir, "desktop", .{ .editor_preview_env = "1" });
    const desktop_plain = try describeWith(a, cfg, f.dir, "desktop", .{});
    try testing.expectEqual(desktop_plain.supported, desktop.supported);
}
