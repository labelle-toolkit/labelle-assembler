//! What the project's INSTALLED backend package says about itself, for the
//! checks that used to need a per-backend table in the assembler
//! (labelle-assembler#1052, Epic #1050).
//!
//! Every door that judges version floors asks here first. A backend whose
//! manifest declares `.requires` is judged by it; one that does not (every
//! release before the field), or that is not on disk yet, is judged by the
//! tables in `version_floors.zig`. Nothing here fetches: `check` and
//! `upgrade` stay offline.

const std = @import("std");
const config = @import("config.zig");
const backend_registry = @import("backend_registry.zig");
const manifest_v2 = @import("codegen/manifest_v2.zig");
const version_floors = @import("version_floors.zig");

pub const Requires = manifest_v2.BackendManifestV2.Requires;

/// Where a door may look for the backend's `.requires`.
pub const Source = union(enum) {
    /// The assembler's own tables only: no I/O.
    tables,
    /// The package on disk, resolved against this project dir.
    installed: []const u8,

    pub fn requires(self: Source, arena: std.mem.Allocator, cfg: config.ProjectConfig) Error!?Requires {
        return switch (self) {
            .tables => null,
            .installed => |dir| if (try manifest(arena, cfg, dir)) |m| m.requires else null,
        };
    }
};

pub const Error = error{ OutOfMemory, BackendManifestParseError };

/// The installed backend's v2 manifest. Null when there is none this
/// assembler generates from: not fetched yet, legacy-only, or a release whose
/// schema it no longer (or does not yet) support, which the minimum-release
/// tables and `generate` explain better.
///
/// A manifest that is there and cannot be read or parsed is an error, never null: its
/// floors are unknown, and judging the project as if it had none would pass
/// a pairing the backend refuses.
pub fn manifest(arena: std.mem.Allocator, cfg: config.ProjectConfig, project_dir: []const u8) Error!?manifest_v2.BackendManifestV2 {
    // A package that does not resolve to a directory is not installed.
    _ = backend_registry.resolveBackendPackage(arena, cfg, project_dir) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return manifest_v2.loadNamedManifest(arena, cfg, project_dir, manifest_v2.V2_MANIFEST_NAME) catch |err| switch (@as(anyerror, err)) {
        error.OutOfMemory => return error.OutOfMemory,
        // No such file.
        error.FileNotFound, error.NotDir => null,
        // A schema this assembler does not generate from.
        error.BackendManifestUnknownVersion,
        error.BackendManifestDeclaresRemovedTarget,
        error.BackendManifestPredatesGamepadPlugin,
        => null,
        // Anything else: it is there, and what it asks for is unknown.
        else => return error.BackendManifestParseError,
    };
}

/// The backend's canonical provider ID (`labelle.bgfx`): the installed
/// manifest's `.id`, else the one an official package is known by. Null for
/// a third-party package that declares none, or that is not installed.
pub fn providerId(arena: std.mem.Allocator, cfg: config.ProjectConfig, project_dir: []const u8) Error!?[]const u8 {
    if (try manifest(arena, cfg, project_dir)) |m| if (m.id) |id| return id;
    const bp = cfg.effectiveBackendPackage() orelse return null;
    const official = version_floors.officialBackendOf(bp) orelse return null;
    return try arena.print("labelle.{s}", .{@tagName(official)});
}

const testing = std.testing;

/// Install a local backend package `<tmp>/be` whose manifest carries `extra`.
fn installBackend(tmp: *std.testing.TmpDir, extra: []const u8) !void {
    try tmp.dir.createDirPath(testing.io, "be");
    const src = try testing.allocator.print(
        \\.{{
        \\    .manifest_version = 2,
        \\    .dir_name = "acme",
        \\    .dep_name = "acme",
        \\    .id = "acme.render",
        \\    .modules = .{{}},
        \\    .platforms = .{{}},
        \\    {s}
        \\}}
    , .{extra});
    defer testing.allocator.free(src);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "be/backend.manifest.v2.zon", .data = src });
}

fn localCfg() config.ProjectConfig {
    return .{
        .name = "g",
        .backend_package = .{ .name = "acme", .repo = "local:be", .version = "" },
        .core_version = "3.0.0",
    };
}

test "Source.installed reads a third-party backend's own core floor; .tables knows nothing of it (#1052)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try installBackend(&tmp, ".requires = .{ .core = .{ .at_least = \"3.2.0\", .why = \"it imports video_frames\" } },");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);

    const cfg = localCfg();
    try testing.expect((try (@as(Source, .tables)).requires(a, cfg)) == null);
    const req = (try (Source{ .installed = dir }).requires(a, cfg)).?;
    const v = (try version_floors.configBackendCoreFloorViolationWith(cfg, req)).?;
    try testing.expectEqualStrings("3.2.0", v.core_floor);
    try testing.expectEqualStrings("acme", v.backend);
    try testing.expect((try version_floors.configBackendCoreFloorViolation(cfg)) == null);
}

test "a backend that is not installed, or declares no .requires, falls back to the tables (#1052)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try installBackend(&tmp, "");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expect((try (Source{ .installed = dir }).requires(a, localCfg())) == null);

    var missing = localCfg();
    missing.backend_package.?.repo = "local:nope";
    try testing.expect((try (Source{ .installed = dir }).requires(a, missing)) == null);
}

test "an installed manifest that does not parse is an error, not 'no requirements' (#1052 review)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The core floor is valid; the Android one is not.
    try installBackend(&tmp, ".requires = .{ .core = .{ .at_least = \"3.2.0\", .why = \"w\" }, .android = .{ .assembler = .{ .at_least = \"soon\", .why = \"w\" } } },");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectError(error.BackendManifestParseError, (Source{ .installed = dir }).requires(a, localCfg()));
}

test "an installed manifest that cannot be read is an error too (#1052 review)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Over the reader's 64 KiB limit: present, never parsed.
    try installBackend(&tmp, "// " ++ @as([70 * 1024]u8, @splat('x')));
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectError(error.BackendManifestParseError, (Source{ .installed = dir }).requires(a, localCfg()));
}

test "any other read failure of an installed manifest is an error: a symlink loop (#1052 review)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "be");
    try tmp.dir.symLink(testing.io, "backend.manifest.v2.zon", "be/backend.manifest.v2.zon", .{});
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectError(error.BackendManifestParseError, (Source{ .installed = dir }).requires(a, localCfg()));
}

test "a manifest of an unsupported schema falls back to the tables, whose message says what to do (#1052 review)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "be");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "be/backend.manifest.v2.zon", .data = ".{ .manifest_version = 99 }" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expect((try (Source{ .installed = dir }).requires(a, localCfg())) == null);
}

test "providerId: the manifest's id, else the official package's, else null (#1052)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try installBackend(&tmp, "");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectEqualStrings("acme.render", (try providerId(a, localCfg(), dir)).?);

    // Not on disk: an official remote is still known, a third party is not.
    var cfg = localCfg();
    cfg.backend_package = .{ .name = "x", .repo = "https://github.com/labelle-toolkit/labelle-bgfx.git", .version = "0.0.1-not-a-release" };
    try testing.expectEqualStrings("labelle.bgfx", (try providerId(a, cfg, dir)).?);
    cfg.backend_package = .{ .name = "x", .repo = "github.com/acme/not-a-real-backend-1052", .version = "0.0.1052" };
    try testing.expect((try providerId(a, cfg, dir)) == null);
}
