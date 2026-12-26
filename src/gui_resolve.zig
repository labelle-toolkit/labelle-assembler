/// GUI plugin resolver — reads gui.labelle manifest and populates resolved_gui on ProjectConfig.
///
/// Lives in the generator package because the fields it produces
/// (`resolved_gui`) are consumed by the generator's `generate()` function.
/// Both the in-process CLI import path and the standalone
/// `labelle-assembler` binary call this through `root.zig`'s re-export.
const std = @import("std");
const legacy_backends = @import("legacy_backends.zig");
const zon_owned = @import("zon_owned.zig");
const config = @import("config.zig");
const cache = @import("cache.zig");
const provider_requires = @import("provider_requires.zig");
const backend_registry = @import("backend_registry.zig");
const manifest_v2 = @import("codegen/manifest_v2.zig");

/// Logs a resolution failure for the user. Silent under `zig test`: the
/// test runner fails any test that logs at error level, and the error-path
/// tests below assert the returned error instead (same pattern as
/// component_collisions.zig).
fn logErr(comptime fmt: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) std.log.err(fmt, args);
}

/// Resolve the GUI plugin reference in the config.
/// Reads gui.labelle from the plugin directory, validates the bridge for
/// the selected backend, and populates cfg.resolved_gui.
pub fn resolveGuiPlugin(allocator: std.mem.Allocator, cfg: *config.ProjectConfig, project_dir: []const u8) !void {
    const gui_ref = cfg.gui orelse return; // null = no GUI

    // The nuklear plugin was removed (labelle-assembler#917): say so before
    // any resolve or fetch, for every reference form.
    if (refersToRemovedNuklear(gui_ref, cfg.*)) {
        std.debug.print("labelle: the nuklear GUI plugin was removed from labelle (labelle-assembler#917); switch `.gui` to clay or imgui\n", .{});
        return error.GuiPluginRemoved;
    }

    // Resolve plugin directory
    const plugin_dir = try resolvePluginDir(allocator, gui_ref, cfg.*, project_dir);

    // Read and parse gui.labelle manifest
    const manifest_path = try std.fs.path.join(allocator, &.{ plugin_dir, "gui.labelle" });
    defer allocator.free(manifest_path);

    const manifest_raw = std.Io.Dir.cwd().readFileAlloc(config.globalIo(), manifest_path, allocator, .limited(64 * 1024)) catch |err| {
        std.debug.print("labelle: could not read GUI manifest '{s}': {any}\n", .{ manifest_path, err });
        std.debug.print("  hint: GUI plugins must contain a gui.labelle manifest file\n", .{});
        return error.GuiManifestNotFound;
    };
    defer allocator.free(manifest_raw);

    const manifest_z = try allocator.dupeSentinel(u8, manifest_raw, 0);
    // Do NOT defer-free manifest_z — the ZON parser returns string slices
    // that reference this buffer. It must stay alive as long as resolved_gui.
    errdefer allocator.free(manifest_z);

    const manifest = zon_owned.fromSliceAlloc(GuiLabelle, allocator, manifest_z, null, .{}) catch |err| {
        std.debug.print("labelle: could not parse GUI manifest '{s}': {any}\n", .{ manifest_path, err });
        return error.GuiManifestParseError;
    };

    // Resolve bridge directory for raw_backend GUIs
    var bridge_dir: ?[]const u8 = null;
    if (manifest.rendering == .raw_backend) {
        if (manifest.bridges == null and manifest.backend_bridges.len == 0) {
            std.debug.print("labelle: GUI plugin '{s}' declares raw_backend rendering but has no bridges\n", .{manifest.name});
            return error.GuiMissingBridges;
        }

        // Only a plugin with ID-keyed bridges needs the backend's ID.
        var id_arena = std.heap.ArenaAllocator.init(allocator);
        defer id_arena.deinit();
        const id = if (manifest.backend_bridges.len == 0) null else provider_requires.providerId(id_arena.allocator(), cfg.*, project_dir) catch |err| {
            // `generate` stops here, before the check that names the file.
            if (err == error.BackendManifestParseError) {
                const dir = backend_registry.resolveBackendPackage(id_arena.allocator(), cfg.*, project_dir) catch "?";
                std.debug.print("labelle: the manifest of backend '{s}' cannot be read or does not parse: {s}{s}{s}\n", .{ cfg.backendName(), dir, std.fs.path.sep_str, manifest_v2.V2_MANIFEST_NAME });
            }
            return err;
        };

        const bridge_def = selectBridge(manifest, id, cfg.backendName()) orelse {
            std.debug.print("labelle: GUI plugin '{s}' requires a bridge for backend '{s}', but none is declared in gui.labelle.\n", .{ manifest.name, cfg.backendName() });
            if (manifest.backend_bridges.len != 0) {
                if (id) |looked_up| {
                    std.debug.print("  looked up provider ID: {s}\n", .{looked_up});
                } else {
                    std.debug.print("  the backend's provider ID is unknown: it is not installed (run `labelle-assembler install`), or its manifest declares no `.id`\n", .{});
                }
            }
            std.debug.print("  available bridges:", .{});
            printAvailableBridges(manifest);
            std.debug.print("\n", .{});
            return error.GuiMissingBridge;
        };

        if (bridge_def.path) |rel_path| {
            // Local bridge path (relative to plugin directory)
            bridge_dir = try std.fs.path.resolveAlloc(allocator, &.{ plugin_dir, rel_path });
        } else {
            std.debug.print("labelle: GUI plugin '{s}' bridge for '{s}' has no .path (remote bridge resolution not yet supported)\n", .{ manifest.name, cfg.backendName() });
            return error.GuiBridgeResolutionNotSupported;
        }

        if (bridge_def.adapter.len == 0) {
            std.debug.print("labelle: GUI plugin '{s}' bridge for '{s}' has empty .adapter name\n", .{ manifest.name, cfg.backendName() });
            return error.GuiBridgeMissingAdapter;
        }

        cfg.resolved_gui = .{
            .name = manifest.name,
            .rendering = manifest.rendering,
            .lifecycle = manifest.lifecycle,
            .plugin_dir = plugin_dir,
            .bridge_dir = bridge_dir,
            .bridge_artifact = bridge_def.adapter,
        };
    } else {
        cfg.resolved_gui = .{
            .name = manifest.name,
            .rendering = manifest.rendering,
            .lifecycle = manifest.lifecycle,
            .plugin_dir = plugin_dir,
        };
    }
}

/// True when `.gui` points at the removed nuklear plugin
/// (labelle-assembler#917), in any reference form:
///   .path    — a dir named `nuklear` / `labelle-nuklear` (`plugins/nuklear`);
///   .package / .url — a repo whose last segment (after
///              `config.normalizeRemote`) is `labelle-nuklear`;
///   .plugin  — a declared `.plugins` entry whose `.subdir` or `.repo` ends
///              that way.
fn refersToRemovedNuklear(ref: config.GuiPlugin, cfg: config.ProjectConfig) bool {
    if (ref.path) |p| return isNuklearSegment(p);
    if (ref.package) |p| return isNuklearSegment(config.normalizeRemote(p));
    if (ref.url) |u| return isNuklearSegment(config.normalizeRemote(u));
    if (ref.plugin) |name| {
        for (cfg.plugins) |plugin| {
            if (!std.mem.eql(u8, plugin.name, name)) continue;
            if (plugin.subdir.len != 0) return isNuklearSegment(plugin.subdir);
            return isNuklearSegment(config.normalizeRemote(plugin.repo));
        }
    }
    return false;
}

/// The last `/`- or `\`-separated segment of `s` is `nuklear` or
/// `labelle-nuklear`.
fn isNuklearSegment(s: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, s, "/\\");
    const sep = std.mem.lastIndexOfAny(u8, trimmed, "/\\:");
    const last = if (sep) |i| trimmed[i + 1 ..] else trimmed;
    return std.mem.eql(u8, last, "nuklear") or std.mem.eql(u8, last, "labelle-nuklear");
}

/// Resolve the plugin directory from a GuiPlugin reference.
///
/// Supports four declaration shapes (see config.GuiPlugin):
///   .path    — a local directory, relative to the project.
///   .plugin  — a named entry in `.plugins`, resolved from the plugin cache.
///   .package — a repo-style package, resolved from the package cache
///              (`~/.labelle/packages/plugins/{package}/{version}`),
///              fetched on demand if absent. Same layout cache.zig uses
///              for regular declared plugins.
///   .url     — a git URL, fetched into a deterministic per-URL cache
///              slot (`~/.labelle/packages/gui-url/{url-hash}/{ref}`).
///              `.version` is mapped to a git ref via `versionToGitRef`
///              (semver → `v`-tag) like every other fetch path, and
///              `.hash` — when set — is the expected commit SHA the
///              checkout is verified against (see cache.fetchGuiUrl).
fn resolvePluginDir(allocator: std.mem.Allocator, ref: config.GuiPlugin, cfg: config.ProjectConfig, project_dir: []const u8) ![]const u8 {
    if (ref.path) |rel_path| {
        // Local path — resolve relative to project directory
        return std.fs.path.resolveAlloc(allocator, &.{ project_dir, rel_path });
    }
    if (ref.plugin) |name| {
        // Reference a declared plugin by name — resolve from the plugin cache
        for (cfg.plugins) |plugin| {
            if (std.mem.eql(u8, plugin.name, name)) {
                return cache.resolvePlugin(allocator, plugin, project_dir);
            }
        }
        logErr("labelle: GUI references plugin '{s}', but no plugin with that name is declared in .plugins", .{name});
        return error.GuiPluginNotFound;
    }
    if (ref.package) |package| {
        // Package reference — resolve from the package cache, fetching
        // into ~/.labelle/packages/plugins/{package}/{version} if absent.
        const version = ref.version orelse {
            logErr("labelle: GUI plugin '.package = \"{s}\"' requires a '.version'", .{package});
            return error.GuiPluginMissingVersion;
        };

        const dir = try cache.resolveGuiPackage(allocator, package, version, project_dir);
        errdefer allocator.free(dir);

        // `local:` versions resolve to an existing on-disk path; never fetched.
        if (config.isLocalVersion(version)) return dir;

        if (!cache.dirExists(dir)) {
            std.log.info("labelle: fetching GUI plugin package {s} {s}", .{ package, version });
            cache.fetchGuiPackage(allocator, package, version) catch |err| {
                logErr("labelle: could not fetch GUI plugin package '{s}' {s}: {s}", .{ package, version, @errorName(err) });
                return error.GuiPluginFetchFailed;
            };
        }
        return dir;
    }
    if (ref.url) |url| {
        // URL reference — fetch the repo into a deterministic per-URL
        // cache slot. `.version`, when set, names the git ref to check
        // out; otherwise the repo's default branch is used.
        //
        // `.version` is routed through `config.versionToGitRef` exactly
        // like every other fetch path (framework/plugin fetchers and the
        // `.package` branch above): a semver `.version` (`0.3.0`) maps to
        // the published release tag `v0.3.0`, while a branch name is used
        // verbatim. Using `.version` raw here would have skipped the
        // `v`-prefix and failed to find a semver release tag.
        const clone_ref: ?[]u8 = if (ref.version) |v|
            try config.versionToGitRef(allocator, v)
        else
            null;
        defer if (clone_ref) |r| allocator.free(r);

        // Cache slot keyed by the resolved git ref ("default" when the
        // repo's default branch is used implicitly).
        const slot = clone_ref orelse "default";

        const dir = try cache.resolveGuiUrl(allocator, url, slot);
        errdefer allocator.free(dir);

        if (!cache.dirExists(dir)) {
            std.log.info("labelle: fetching GUI plugin from {s} ({s})", .{ url, slot });
            // `.hash`, when set, is the expected commit SHA the checkout
            // must resolve to — fetchGuiUrl verifies it (see its doc
            // comment for the `.url`+`hash` contract). When null the
            // plugin is fetched unpinned and fetchGuiUrl warns.
            cache.fetchGuiUrl(allocator, url, slot, clone_ref, ref.hash) catch |err| {
                logErr("labelle: could not fetch GUI plugin from '{s}': {s}", .{ url, @errorName(err) });
                return error.GuiPluginFetchFailed;
            };
        } else if (ref.hash) |sha| {
            // Cache HIT against a pinned `.hash`: the cached checkout may
            // come from an earlier unpinned (or differently-pinned) fetch,
            // so the cache slot's existence alone proves nothing. Re-verify
            // the checked-out commit against `.hash` on *every* resolution.
            // `.url` checkouts retain their `.git` directory precisely so
            // this re-verification can run (see cache.fetchGuiUrl). A
            // mismatched or unverifiable checkout is a hard error — the
            // build must never proceed against an unexpected revision.
            cache.verifyGuiUrlHash(allocator, dir, sha) catch {
                return error.GuiUrlHashMismatch;
            };
        }
        return dir;
    }
    // Malformed GuiPlugin — none of the four reference fields is set.
    logErr("labelle: GUI plugin reference must set one of .path, .plugin, .package, or .url", .{});
    return error.GuiPluginResolutionNotSupported;
}

// ── gui.labelle manifest types (ZON-parseable) ──────────────────────

const BridgeDef = struct {
    adapter: []const u8 = "",
    path: ?[]const u8 = null,
};

const Bridges = struct {
    /// ACCEPTED AND IGNORED. The raylib backend was removed
    /// (labelle-assembler#941), but released labelle-imgui manifests still
    /// declare a `.raylib` (rlImGui) bridge and `gui.labelle` is parsed
    /// strictly, so dropping the field would break those pins. It never
    /// selects a bridge (`ignored_bridges`).
    raylib: ?BridgeDef = null,
    /// ACCEPTED AND IGNORED. The sokol backend was removed
    /// (labelle-assembler#914), but every released labelle-imgui up to
    /// v0.19.0 still declares a `.sokol` bridge and `gui.labelle` is parsed
    /// strictly, so dropping the field would break those pins. It never
    /// selects a bridge (`ignored_bridges`).
    sokol: ?BridgeDef = null,
    sdl: ?BridgeDef = null,
    bgfx: ?BridgeDef = null,
    wgpu: ?BridgeDef = null,
};

const LibraryDef = struct {
    package: []const u8 = "",
};

const GuiLabelle = struct {
    name: []const u8,
    library: LibraryDef = .{},
    rendering: config.RenderingMode,
    lifecycle: config.GuiLifecycle = .{},
    /// Bridges by backend NAME, one field per first-party backend. Kept for
    /// released GUI plugins; `.backend_bridges` replaces it (#1052).
    bridges: ?Bridges = null,
    /// Bridges by provider ID (`labelle.bgfx`, `acme.render`), so a GUI
    /// plugin can support a backend this assembler has never heard of
    /// (#1052). Wins over `.bridges`. A plugin that sets it needs an
    /// assembler with this field: `gui.labelle` is parsed strictly.
    backend_bridges: []const IdBridge = &.{},
};

const IdBridge = struct {
    /// The provider ID, as in the backend manifest's `.id`.
    backend: []const u8,
    adapter: []const u8 = "",
    path: ?[]const u8 = null,
};

/// The bridge for a backend: by provider ID in `.backend_bridges`, else by
/// name in the older `.bridges`.
fn selectBridge(manifest: GuiLabelle, id: ?[]const u8, name: []const u8) ?BridgeDef {
    if (id) |want| for (manifest.backend_bridges) |b| {
        if (std.mem.eql(u8, b.backend, want)) return .{ .adapter = b.adapter, .path = b.path };
    };
    return getBridgeForBackendName(manifest.bridges orelse return null, name);
}

/// Select the GUI bridge variant for a backend by its NAME (not the closed
/// `config.Backend` enum). An EXTERNAL backend named only by package has no
/// meaningful tag (#386), so keying off the enum would mis-select another
/// backend's bridge for, e.g., an out-of-tree bgfx.
/// Matching on `cfg.backendName()` resolves an external "bgfx" to `bridges.bgfx`
/// and stays byte-identical for built-ins (their name IS the enum tag). A name
/// with no matching bridge field (the null backend, or a third-party backend
/// the GUI plugin declares no bridge for) returns null — the caller emits the
/// "no bridge for backend X" diagnostic.
fn getBridgeForBackendName(bridges: Bridges, name: []const u8) ?BridgeDef {
    // Match the backend name against the `Bridges` field of the same name. Using
    // reflection (rather than a hardcoded per-backend switch) keeps this in lock-
    // step with the struct — adding a bridge field needs no change here.
    inline for (@typeInfo(Bridges).@"struct".field_names) |f_name| {
        if (comptime isIgnoredBridge(f_name)) continue;
        if (std.mem.eql(u8, name, f_name)) return @field(bridges, f_name);
    }
    return null;
}

/// `Bridges` fields kept only so older `gui.labelle` files still parse; they
/// never select a bridge.
const ignored_bridges = [_][]const u8{ "raylib", "sokol" };

fn isIgnoredBridge(f_name: []const u8) bool {
    for (ignored_bridges) |ignored| {
        if (std.mem.eql(u8, f_name, ignored)) return true;
    }
    return false;
}

fn printAvailableBridges(manifest: GuiLabelle) void {
    var first = true;
    for (manifest.backend_bridges) |b| {
        if (!first) std.debug.print(",", .{});
        std.debug.print(" {s}", .{b.backend});
        first = false;
    }
    const bridges = manifest.bridges orelse return;
    inline for (.{ "sdl", "bgfx", "wgpu" }) |name| {
        if (@field(bridges, name) != null) {
            if (!first) std.debug.print(",", .{});
            std.debug.print(" {s}", .{name});
            first = false;
        }
    }
}

// ── Tests ────────────────────────────────────────────────────────────

test "resolvePluginDir: malformed GuiPlugin (no field set) is rejected" {
    const alloc = std.testing.allocator;
    const cfg: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t" };
    const ref: config.GuiPlugin = .{};
    try std.testing.expectError(
        error.GuiPluginResolutionNotSupported,
        resolvePluginDir(alloc, ref, cfg, "/tmp/project"),
    );
}

test "resolvePluginDir: .package without .version is rejected" {
    const alloc = std.testing.allocator;
    const cfg: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t" };
    const ref: config.GuiPlugin = .{ .package = "github.com/labelle-toolkit/labelle-imgui" };
    try std.testing.expectError(
        error.GuiPluginMissingVersion,
        resolvePluginDir(alloc, ref, cfg, "/tmp/project"),
    );
}

test "resolvePluginDir: .package with a local: version resolves the local dir" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Project dir with a sibling local GUI plugin checkout.
    try tmp.dir.createDirPath(std.testing.io, "project");
    try tmp.dir.createDirPath(std.testing.io, "gui-plugin");

    const project_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "project", alloc);
    defer alloc.free(project_abs);
    const plugin_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "gui-plugin", alloc);
    defer alloc.free(plugin_abs);

    const cfg: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t" };
    const ref: config.GuiPlugin = .{
        .package = "github.com/labelle-toolkit/labelle-imgui",
        .version = "local:../gui-plugin",
    };

    const dir = try resolvePluginDir(alloc, ref, cfg, project_abs);
    defer alloc.free(dir);

    try std.testing.expectEqualStrings(plugin_abs, dir);
}

test "resolveGuiUrl: deterministic, distinct per-URL, ref is the leaf component" {
    const alloc = std.testing.allocator;

    const a1 = try cache.resolveGuiUrl(alloc, "https://example.com/gui.git", "v1.0.0");
    defer alloc.free(a1);
    const a2 = try cache.resolveGuiUrl(alloc, "https://example.com/gui.git", "v1.0.0");
    defer alloc.free(a2);
    const b = try cache.resolveGuiUrl(alloc, "https://example.com/other.git", "v1.0.0");
    defer alloc.free(b);

    // Same URL + ref → identical path.
    try std.testing.expectEqualStrings(a1, a2);
    // Different URL → different path.
    try std.testing.expect(!std.mem.eql(u8, a1, b));
    // The ref is the final path component.
    try std.testing.expectEqualStrings("v1.0.0", std.fs.path.basename(a1));
    // The slot lives under the packages/gui-url tree.
    try std.testing.expect(std.mem.indexOf(u8, a1, "gui-url") != null);
}

test "resolveGuiPackage: local: version bypasses the cache and resolves on disk" {
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(std.testing.io, "project");
    try tmp.dir.createDirPath(std.testing.io, "imgui-src");

    const project_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "project", alloc);
    defer alloc.free(project_abs);
    const src_abs = try tmp.dir.realPathFileAlloc(std.testing.io, "imgui-src", alloc);
    defer alloc.free(src_abs);

    const dir = try cache.resolveGuiPackage(
        alloc,
        "github.com/labelle-toolkit/labelle-imgui",
        "local:../imgui-src",
        project_abs,
    );
    defer alloc.free(dir);

    try std.testing.expectEqualStrings(src_abs, dir);
}

test "resolvePluginDir: .url with a semver .version uses the v-prefixed tag as the cache slot" {
    // Regression for the opencode MAJOR: the `.url` path must route
    // `.version` through config.versionToGitRef just like every other
    // fetch path — a semver `.version` resolves to the `v`-prefixed
    // release tag. The cache slot is keyed by the resolved git ref, so
    // a semver `.version` lands under a `v`-prefixed leaf.
    const alloc = std.testing.allocator;

    const git_ref = try config.versionToGitRef(alloc, "0.3.0");
    defer alloc.free(git_ref);
    try std.testing.expectEqualStrings("v0.3.0", git_ref);

    const dir = try cache.resolveGuiUrl(alloc, "https://example.com/gui.git", git_ref);
    defer alloc.free(dir);
    // The slot leaf is the resolved git ref, not the raw version.
    try std.testing.expectEqualStrings("v0.3.0", std.fs.path.basename(dir));
}

test "resolvePluginDir: .url with a branch .version uses the ref verbatim as the cache slot" {
    // The other half of versionToGitRef: a non-semver `.version` (a
    // branch name) is used verbatim — no `v` prefix.
    const alloc = std.testing.allocator;

    const git_ref = try config.versionToGitRef(alloc, "main");
    defer alloc.free(git_ref);
    try std.testing.expectEqualStrings("main", git_ref);

    const dir = try cache.resolveGuiUrl(alloc, "https://example.com/gui.git", git_ref);
    defer alloc.free(dir);
    try std.testing.expectEqualStrings("main", std.fs.path.basename(dir));
}

test "resolveGuiPackage: a release version maps to the packages/plugins cache slot" {
    const alloc = std.testing.allocator;

    const dir = try cache.resolveGuiPackage(
        alloc,
        "github.com/labelle-toolkit/labelle-imgui",
        "0.3.0",
        null,
    );
    defer alloc.free(dir);

    // Same layout regular declared plugins use: plugins/{repo}/{version}.
    try std.testing.expect(std.mem.indexOf(u8, dir, "plugins") != null);
    // Compare with `/` separators: on Windows the cache joins the repo id
    // (which keeps its `/`) with `\\`, so the path can mix both.
    const normalized = try alloc.dupe(u8, dir);
    defer alloc.free(normalized);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    try std.testing.expect(std.mem.endsWith(u8, normalized, "github.com/labelle-toolkit/labelle-imgui/0.3.0"));
}

test "getBridgeForBackendName: external backend selects its bridge by NAME, not the enum default" {
    // Regression (#386): an external `.backend_package` left `cfg.backend` at
    // an unrelated enum default, so selecting the GUI bridge by the enum
    // pulled that backend's bridge into a bgfx game. Selecting by
    // `backendName()` resolves an external "bgfx" to the bgfx bridge.
    // Surfaced by building Flying Platform (bgfx + imgui) against the
    // out-of-tree labelle-bgfx package.
    const bridges = Bridges{
        .sdl = .{ .adapter = "sdl_imgui", .path = "bridges/sdl" },
        .bgfx = .{ .adapter = "bgfx_imgui", .path = "bridges/bgfx" },
    };

    // External bgfx (backendName "bgfx") → the bgfx bridge, NOT sdl.
    const ext = getBridgeForBackendName(bridges, "bgfx").?;
    try std.testing.expectEqualStrings("bgfx_imgui", ext.adapter);

    // Built-ins still resolve by their (tag-equal) name — unchanged behavior.
    try std.testing.expectEqualStrings("sdl_imgui", getBridgeForBackendName(bridges, "sdl").?.adapter);
    // A name with no declared bridge (null backend / unknown third-party) → null.
    try std.testing.expect(getBridgeForBackendName(bridges, "sokol") == null);
    try std.testing.expect(getBridgeForBackendName(bridges, "somethirdparty") == null);
}

test "gui.labelle: .backend_bridges selects by provider ID, wins over .bridges, and falls back to it (#1052)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const src: [:0]const u8 =
        \\.{
        \\    .name = "imgui",
        \\    .rendering = .raw_backend,
        \\    .bridges = .{
        \\        .bgfx = .{ .adapter = "old_bgfx", .path = "./old" },
        \\        .sdl = .{ .adapter = "old_sdl", .path = "./sdl" },
        \\    },
        \\    .backend_bridges = .{
        \\        .{ .backend = "labelle.bgfx", .adapter = "new_bgfx", .path = "./new" },
        \\        .{ .backend = "acme.render", .adapter = "acme", .path = "./acme" },
        \\    },
        \\}
    ;
    const m = try zon_owned.fromSliceAlloc(GuiLabelle, ar.allocator(), src, null, .{});
    try std.testing.expectEqualStrings("new_bgfx", selectBridge(m, "labelle.bgfx", "bgfx").?.adapter);
    // The ID decides, whatever the project calls the package.
    try std.testing.expectEqualStrings("acme", selectBridge(m, "acme.render", "my_backend").?.adapter);
    // Not listed by ID, or no ID known: the name-keyed bridges still work.
    try std.testing.expectEqualStrings("old_sdl", selectBridge(m, "labelle.sdl", "sdl").?.adapter);
    try std.testing.expectEqualStrings("old_bgfx", selectBridge(m, null, "bgfx").?.adapter);
    try std.testing.expect(selectBridge(m, "acme.other", "other") == null);
}

test "resolveGuiPlugin: an ID-keyed bridge is found through the installed backend's manifest (#1052)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui/bridge");
    try tmp.dir.createDirPath(io, "be");
    try tmp.dir.writeFile(io, .{ .sub_path = "gui/gui.labelle", .data =
        \\.{ .name = "g", .rendering = .raw_backend, .backend_bridges = .{ .{ .backend = "acme.render", .adapter = "acme_bridge", .path = "./bridge" } } }
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "be/backend.manifest.v2.zon", .data =
        \\.{ .manifest_version = 2, .dir_name = "acme", .dep_name = "acme", .id = "acme.render", .modules = .{}, .platforms = .{} }
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    var cfg: config.ProjectConfig = .{
        .name = "p",
        .backend_package = .{ .name = "whatever", .repo = "local:be", .version = "" },
        .gui = .{ .path = "gui" },
    };
    try resolveGuiPlugin(a, &cfg, dir);
    try std.testing.expectEqualStrings("acme_bridge", cfg.resolved_gui.?.bridge_artifact);
}

test "resolveGuiPlugin: with the backend not installed, an ID-keyed bridge works for an official one and is refused for a third party (#1052 review)" {
    var ar = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "gui");
    try tmp.dir.writeFile(io, .{ .sub_path = "gui/gui.labelle", .data =
        \\.{ .name = "g", .rendering = .raw_backend, .backend_bridges = .{
        \\    .{ .backend = "labelle.bgfx", .adapter = "bgfx_bridge", .path = "./b" },
        \\    .{ .backend = "acme.render", .adapter = "acme_bridge", .path = "./a" },
        \\} }
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A version no cache holds: not installed.
    var cfg: config.ProjectConfig = .{
        .name = "p",
        .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.0.1052" },
        .gui = .{ .path = "gui" },
    };
    try resolveGuiPlugin(a, &cfg, dir);
    try std.testing.expectEqualStrings("bgfx_bridge", cfg.resolved_gui.?.bridge_artifact);
    // Only its manifest knows a third party's ID, and `generate` cannot run
    // without that manifest either.
    cfg.backend_package = .{ .name = "acme", .repo = "github.com/acme/not-a-real-backend-1052", .version = "0.0.1052" };
    try std.testing.expectError(error.GuiMissingBridge, resolveGuiPlugin(a, &cfg, dir));
}

test "gui.labelle: a released imgui manifest's .sokol / .raylib bridges still parse but never select (labelle-assembler#914, #941)" {
    // labelle-imgui v0.19.0's gui.labelle, verbatim: it still declares the
    // sokol bridge. The strict parse must accept it, and no backend name may
    // select it now that sokol is gone.
    const src: [:0]const u8 =
        \\.{
        \\    .name = "imgui",
        \\    .library = .{ .package = "cimgui" },
        \\    .rendering = .raw_backend,
        \\    .lifecycle = .{ .init = true, .shutdown = true },
        \\    .bridges = .{
        \\        .raylib = .{ .adapter = "rlimgui_bridge", .path = "./bridges/raylib" },
        \\        .sokol = .{ .adapter = "sokol_imgui_bridge", .path = "./bridges/sokol" },
        \\        .bgfx = .{ .adapter = "bgfx_imgui_bridge", .path = "./bridges/bgfx" },
        \\    },
        \\}
    ;
    const alloc = std.testing.allocator;
    const manifest = try zon_owned.fromSliceAlloc(GuiLabelle, alloc, src, null, .{});
    defer zon_owned.free(alloc, manifest);
    const bridges = manifest.bridges.?;
    try std.testing.expect(bridges.sokol != null);
    try std.testing.expect(getBridgeForBackendName(bridges, "sokol") == null);
    try std.testing.expectEqualStrings("bgfx_imgui_bridge", getBridgeForBackendName(bridges, "bgfx").?.adapter);
    // Same for its `.raylib` bridge, now that raylib is gone (#941).
    try std.testing.expect(bridges.raylib != null);
    try std.testing.expect(getBridgeForBackendName(bridges, "raylib") == null);
}

test "refersToRemovedNuklear: every reference form is caught; others are not (#917)" {
    const t = std.testing;
    const none: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t" };
    try t.expect(refersToRemovedNuklear(.{ .path = "../plugins/nuklear" }, none));
    try t.expect(refersToRemovedNuklear(.{ .path = "vendor/labelle-nuklear/" }, none));
    try t.expect(refersToRemovedNuklear(.{ .package = "github.com/labelle-toolkit/labelle-nuklear", .version = "1.0.0" }, none));
    try t.expect(refersToRemovedNuklear(.{ .url = "https://github.com/labelle-toolkit/labelle-nuklear.git" }, none));

    const plugins = [_]config.PluginDep{
        .{ .name = "nk", .repo = "github.com/labelle-toolkit/labelle-assembler", .version = "0.137.0", .subdir = "plugins/nuklear" },
        .{ .name = "nk2", .repo = "git+https://github.com/acme/labelle-nuklear?ref=v1" },
        .{ .name = "ui", .repo = "github.com/labelle-toolkit/labelle-assembler", .version = "0.137.0", .subdir = "plugins/imgui" },
    };
    const cfg: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t", .plugins = &plugins };
    try t.expect(refersToRemovedNuklear(.{ .plugin = "nk" }, cfg));
    try t.expect(refersToRemovedNuklear(.{ .plugin = "nk2" }, cfg));
    try t.expect(!refersToRemovedNuklear(.{ .plugin = "ui" }, cfg));
    try t.expect(!refersToRemovedNuklear(.{ .path = "../plugins/imgui" }, none));
    try t.expect(!refersToRemovedNuklear(.{ .path = "../nuklear-extras" }, none));
    try t.expect(!refersToRemovedNuklear(.{ .package = "github.com/acme/labelle-clay", .version = "1.0.0" }, none));
}

test "resolveGuiPlugin: a nuklear reference fails with GuiPluginRemoved before any resolve (#917)" {
    var cfg: config.ProjectConfig = .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t", .gui = .{ .path = "../plugins/nuklear" } };
    try std.testing.expectError(error.GuiPluginRemoved, resolveGuiPlugin(std.testing.allocator, &cfg, "/nonexistent/project"));
}
