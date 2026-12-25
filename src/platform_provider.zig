//! Platform provider composition (labelle-assembler#996, epic bgfx#301).
//!
//! A platform provider is an ordinary `.plugins` entry whose `plugin.labelle`
//! declares a `.platform` block:
//!
//!     .platform = .{
//!         .contract = 1,
//!         .targets = .{ "android" },
//!         .module = "labelle_android", // optional
//!     },
//!
//! and ships `platform.hook.zig` (std only) at its package root, exporting
//!
//!     pub fn configure(b: *std.Build, ctx: anytype) <Configured>
//!     pub fn wire(b: *std.Build, ctx: anytype) void
//!
//! The generated build.zig calls `configure` before the backend's
//! `b.dependency` (so the provider can supply toolchain settings the backend's
//! own build script needs), forwards the backend-declared `.platform_options`
//! from the result, injects the provider module under `platform_provider`
//! (sharing the game's core), and calls `wire` once on the game artifact,
//! before the backend's `post_wire`.
//!
//! The assembler only reads manifests: no package, NDK or Emscripten name is
//! known here. A project without a provider for the generate target keeps a
//! byte-identical build.zig.

const std = @import("std");
const legacy_backends = @import("legacy_backends.zig");
const config = @import("config.zig");
const cache = @import("cache.zig");
const zon_owned = @import("zon_owned.zig");
const write_if_changed = @import("write_if_changed.zig");

const ProjectConfig = config.ProjectConfig;

/// The platform hook contract versions this assembler implements.
pub const SUPPORTED_CONTRACT: u32 = 1;
/// The file a provider ships at its package root.
pub const HOOK_FILENAME = "platform.hook.zig";
/// The name the hook is staged under, next to the generated build.zig.
pub const STAGED_NAME = "platform_provider_build_hook.zig";
/// The import key the provider module is injected under, in backend modules
/// that declare it and in the game root.
pub const IMPORT_KEY = "platform_provider";

pub const Error = error{
    MultiplePlatformProviders,
    PlatformContractUnsupported,
    PlatformHookMissing,
    PlatformDeclarationInvalid,
};

/// The `.platform` block of a plugin.labelle.
pub const Declaration = struct {
    contract: u32,
    targets: []const []const u8 = &.{},
    module: ?[]const u8 = null,
};

const ManifestView = struct {
    platform: ?Declaration = null,
};

/// The provider selected for the generate target.
pub const Selected = struct {
    /// Borrowed from `cfg.plugins[i].name`.
    plugin_name: []const u8,
    /// Owned. The provider module to inject, or null for a build-only provider.
    module: ?[]const u8,
    /// Owned. Absolute path of the provider's `platform.hook.zig`.
    hook_path: []const u8,

    pub fn deinit(self: Selected, allocator: std.mem.Allocator) void {
        if (self.module) |m| allocator.free(m);
        allocator.free(self.hook_path);
    }
};

/// Parse the `.platform` block from plugin.labelle source. Null when absent.
/// Caller frees the result with `zon_owned.free`.
pub fn parseDeclaration(allocator: std.mem.Allocator, source: []const u8) !?Declaration {
    const z = try allocator.dupeSentinel(u8, source, 0);
    defer allocator.free(z);
    const view = zon_owned.fromSliceAlloc(ManifestView, allocator, z, null, .{
        .ignore_unknown_fields = true,
    }) catch return error.PlatformDeclarationInvalid;
    return view.platform;
}

fn servesTarget(decl: Declaration, platform: []const u8) bool {
    for (decl.targets) |t| if (std.mem.eql(u8, t, platform)) return true;
    return false;
}

/// One candidate: a plugin and its parsed declaration (no filesystem).
pub const Candidate = struct {
    plugin_name: []const u8,
    decl: Declaration,
};

/// Pick the single candidate that serves `platform`. Pure; the fs-facing
/// `select` feeds it. Returns the index, or null when none serves it.
pub fn pick(candidates: []const Candidate, platform: []const u8) Error!?usize {
    var found: ?usize = null;
    for (candidates, 0..) |c, i| {
        if (!servesTarget(c.decl, platform)) continue;
        if (c.decl.contract != SUPPORTED_CONTRACT) {
            std.debug.print(
                "labelle-assembler: plugin '{s}' declares platform hook contract {d}; this assembler supports contract {d}. " ++
                    "Use a provider release for contract {d}, or upgrade the assembler.\n",
                .{ c.plugin_name, c.decl.contract, SUPPORTED_CONTRACT, SUPPORTED_CONTRACT },
            );
            return error.PlatformContractUnsupported;
        }
        if (found) |f| {
            std.debug.print(
                "labelle-assembler: plugins '{s}' and '{s}' both declare themselves the platform provider for target '{s}'. " ++
                    "A project uses one provider per target: remove one of them from .plugins.\n",
                .{ candidates[f].plugin_name, c.plugin_name, platform },
            );
            return error.MultiplePlatformProviders;
        }
        found = i;
    }
    return found;
}

/// Find the platform provider for `cfg.platform` among the declared plugins.
/// Null when no plugin declares one (the common case).
pub fn select(allocator: std.mem.Allocator, cfg: ProjectConfig, project_dir: []const u8) !?Selected {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const platform = @tagName(cfg.platform);

    var candidates: std.ArrayList(Candidate) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    defer {
        for (candidates.items) |c| zon_owned.free(allocator, c.decl);
        candidates.deinit(allocator);
        for (dirs.items) |d| allocator.free(d);
        dirs.deinit(allocator);
    }

    for (cfg.plugins) |plugin| {
        // A plugin that cannot be resolved fails elsewhere in the pipeline.
        const dir = cache.resolvePlugin(allocator, plugin, project_dir) catch continue;
        var keep_dir = false;
        defer if (!keep_dir) allocator.free(dir);

        const manifest_path = try std.fs.path.join(allocator, &.{ dir, "plugin.labelle" });
        defer allocator.free(manifest_path);
        const source = cwd.readFileAlloc(io, manifest_path, allocator, .limited(1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        defer allocator.free(source);

        const decl = parseDeclaration(allocator, source) catch |err| {
            std.debug.print("labelle-assembler: plugin '{s}': the .platform block in {s} is invalid\n", .{ plugin.name, manifest_path });
            return err;
        } orelse continue;
        errdefer zon_owned.free(allocator, decl);
        try candidates.append(allocator, .{ .plugin_name = plugin.name, .decl = decl });
        try dirs.append(allocator, dir);
        keep_dir = true;
    }

    const index = (try pick(candidates.items, platform)) orelse return null;
    const chosen = candidates.items[index];

    const hook_path = try std.fs.path.join(allocator, &.{ dirs.items[index], HOOK_FILENAME });
    errdefer allocator.free(hook_path);
    cwd.access(io, hook_path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            std.debug.print(
                "labelle-assembler: plugin '{s}' declares .platform but ships no {s} at its package root ({s})\n",
                .{ chosen.plugin_name, HOOK_FILENAME, dirs.items[index] },
            );
            return error.PlatformHookMissing;
        },
        else => return err,
    };

    const module = if (chosen.decl.module) |m| try allocator.dupe(u8, m) else null;
    return .{ .plugin_name = chosen.plugin_name, .module = module, .hook_path = hook_path };
}

/// Copy the provider's hook next to the generated build.zig. Without a
/// provider, remove a hook left by an earlier generate (the provider was
/// dropped from the project), so the output dir holds no stale copy.
pub fn stage(allocator: std.mem.Allocator, selected: ?Selected, target_dir: []const u8) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const s = selected orelse {
        var dir = cwd.openDir(io, target_dir, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        defer dir.close(io);
        dir.deleteFile(io, STAGED_NAME) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
        return;
    };
    const content = try cwd.readFileAlloc(io, s.hook_path, allocator, .limited(1024 * 1024));
    defer allocator.free(content);
    var dir = try cwd.openDir(io, target_dir, .{});
    defer dir.close(io);
    _ = try write_if_changed.writeIfChanged(io, dir, STAGED_NAME, content);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "parseDeclaration: reads the .platform block and ignores the rest" {
    const decl = (try parseDeclaration(testing.allocator,
        \\.{ .name = "fake", .manifest_version = 1, .commands = .{},
        \\   .platform = .{ .contract = 1, .targets = .{ "android", "wasm" }, .module = "fake_rt" } }
    )).?;
    defer zon_owned.free(testing.allocator, decl);
    try testing.expectEqual(@as(u32, 1), decl.contract);
    try testing.expectEqual(@as(usize, 2), decl.targets.len);
    try testing.expectEqualStrings("wasm", decl.targets[1]);
    try testing.expectEqualStrings("fake_rt", decl.module.?);
}

test "parseDeclaration: a manifest with no .platform is not a provider" {
    try testing.expect((try parseDeclaration(testing.allocator, ".{ .name = \"p\", .manifest_version = 1 }")) == null);
}

test "parseDeclaration: a malformed .platform block is an error" {
    try testing.expectError(error.PlatformDeclarationInvalid, parseDeclaration(testing.allocator, ".{ .platform = .{ .targets = .{ \"android\" } } }"));
}

test "pick: the provider serving the target wins; others are ignored" {
    const c = [_]Candidate{
        .{ .plugin_name = "fake_web", .decl = .{ .contract = 1, .targets = &.{"wasm"} } },
        .{ .plugin_name = "fake_android", .decl = .{ .contract = 1, .targets = &.{"android"} } },
    };
    try testing.expectEqual(@as(?usize, 1), try pick(&c, "android"));
    try testing.expectEqual(@as(?usize, 0), try pick(&c, "wasm"));
    try testing.expectEqual(@as(?usize, null), try pick(&c, "desktop"));
}

test "pick: two providers for one target is an error" {
    const c = [_]Candidate{
        .{ .plugin_name = "a", .decl = .{ .contract = 1, .targets = &.{"android"} } },
        .{ .plugin_name = "b", .decl = .{ .contract = 1, .targets = &.{ "wasm", "android" } } },
    };
    try testing.expectError(error.MultiplePlatformProviders, pick(&c, "android"));
    try testing.expectEqual(@as(?usize, 1), try pick(&c, "wasm"));
}

test "pick: an unsupported contract is an error only for the target it serves" {
    const c = [_]Candidate{
        .{ .plugin_name = "future", .decl = .{ .contract = 2, .targets = &.{"android"} } },
    };
    try testing.expectError(error.PlatformContractUnsupported, pick(&c, "android"));
    try testing.expectEqual(@as(?usize, null), try pick(&c, "wasm"));
}

fn writeFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "select: finds the provider on disk; a declared provider without its hook fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "prov");
    try tmp.dir.createDirPath(io, "plain");
    try writeFile(tmp.dir, "prov/plugin.labelle", ".{ .name = \"prov\", .platform = .{ .contract = 1, .targets = .{ \"android\" }, .module = \"prov_rt\" } }");
    try writeFile(tmp.dir, "plain/plugin.labelle", ".{ .name = \"plain\", .manifest_version = 1 }");

    const project_dir = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(project_dir);
    const plugins = [_]config.PluginDep{
        .{ .name = "plain", .repo = "@plain" },
        .{ .name = "prov", .repo = "@prov" },
    };

    // Declared, but platform.hook.zig is missing.
    try testing.expectError(error.PlatformHookMissing, select(testing.allocator, .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t", .platform = .android, .plugins = &plugins }, project_dir));

    try writeFile(tmp.dir, "prov/platform.hook.zig", "// hook\n");
    const s = (try select(testing.allocator, .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t", .platform = .android, .plugins = &plugins }, project_dir)).?;
    defer s.deinit(testing.allocator);
    try testing.expectEqualStrings("prov", s.plugin_name);
    try testing.expectEqualStrings("prov_rt", s.module.?);
    try testing.expect(std.mem.endsWith(u8, s.hook_path, HOOK_FILENAME));

    // The same project generating for desktop has no provider.
    try testing.expect((try select(testing.allocator, .{ .backend_package = legacy_backends.lastDefault(.bgfx), .name = "t", .platform = .desktop, .plugins = &plugins }, project_dir)) == null);

    // Staging copies the hook under the fixed sibling name.
    try tmp.dir.createDirPath(io, "out");
    const out = try std.fs.path.join(testing.allocator, &.{ project_dir, "out" });
    defer testing.allocator.free(out);
    try stage(testing.allocator, s, out);
    const staged = try tmp.dir.readFileAlloc(io, "out/" ++ STAGED_NAME, testing.allocator, .limited(1024));
    defer testing.allocator.free(staged);
    try testing.expectEqualStrings("// hook\n", staged);

    // The provider leaves the project: the next generate removes the copy.
    try stage(testing.allocator, null, out);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "out/" ++ STAGED_NAME, .{}));
    // And with nothing staged it is a no-op.
    try stage(testing.allocator, null, out);
}
