//! The four backends labelle-assembler used to know by name, FROZEN as they
//! were when the list was removed (labelle-assembler#1052, Epic #1050).
//!
//! A project names its backend package and version itself
//! (`.backend_package`), and nothing here selects or defaults a backend. The
//! table answers two questions about the past:
//!
//!   * what did `.backend = .<tag>` mean? `removed_backend_key.zig` prints
//!     that package, and `upgrade backend` writes it (`lastDefault`).
//!   * is this package a release from before backends declared their own
//!     `.requires` / `.game_materials` / wasm `.lifecycle`? Those releases
//!     are judged by the tables in `version_floors.zig` and
//!     `material_pipeline.zig`, keyed by the official repo (`of`).
//!
//! Do not add a backend or raise a version here: a new backend, and a new
//! release of these four, describe themselves in their manifest
//! (`docs/backend-requirements.md`).

const std = @import("std");
const config = @import("config.zig");

pub const Backend = enum { sdl, bgfx, wgpu, null };

/// The package `.backend = .<tag>` resolved to in the last assembler that
/// accepted it.
pub fn lastDefault(backend: Backend) config.PluginDep {
    return switch (backend) {
        .bgfx => .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.59.2" },
        .wgpu => .{ .name = "wgpu", .repo = "github.com/labelle-toolkit/labelle-wgpu", .version = "0.9.0" },
        .null => .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.5.0" },
        .sdl => .{ .name = "sdl", .repo = "github.com/labelle-toolkit/labelle-sdl", .version = "0.8.1" },
    };
}

/// Which of the four `bp` is a release of, by its repo; null for any other
/// package. Every spelling of the official remote the fetch path accepts
/// counts (`config.sameRemote`, #742); the package NAME never does, a project
/// can call it anything.
pub fn of(bp: config.PluginDep) ?Backend {
    for (std.enums.values(Backend)) |b| {
        if (config.sameRemote(bp.repo, lastDefault(b).repo)) return b;
    }
    return null;
}

/// Whether `bp` is an official release whose build hook still needs
/// `HookContext.ios_sdk_path`: it declares the field without a default, so a
/// `post_wire` call that leaves it out does not compile. Newer releases give it
/// a default (labelle-bgfx#334, labelle-wgpu#35).
pub fn hookNeedsIosSdkPath(bp: config.PluginDep) bool {
    const optional_since = switch (of(bp) orelse return false) {
        .bgfx => "0.61.1",
        .wgpu => "0.9.1",
        .sdl, .null => return false,
    };
    // `v0.59.2` is a ref that names the same release as `0.59.2`. Any other
    // branch or commit is taken as current.
    const version = if (std.mem.startsWith(u8, bp.version, "v")) bp.version[1..] else bp.version;
    if (!config.isTagVersion(version)) return false;
    return !(config.pinAtLeast(version, optional_since) catch return false);
}

test "hookNeedsIosSdkPath: only official releases from before the default (#959)" {
    const bgfx = lastDefault(.bgfx).repo;
    const wgpu = lastDefault(.wgpu).repo;
    for ([_]struct { []const u8, []const u8, bool }{
        .{ bgfx, "0.59.2", true },
        .{ bgfx, "0.61.0", true },
        .{ bgfx, "0.61.1", false },
        .{ bgfx, "v0.59.2", true },
        .{ bgfx, "v0.62.0", false },
        .{ bgfx, "main", false },
        .{ wgpu, "0.9.0", true },
        .{ wgpu, "0.10.0", false },
        .{ lastDefault(.null).repo, "0.5.0", false },
        .{ "local:../labelle-bgfx", "", false },
    }) |c| try std.testing.expectEqual(c[2], hookNeedsIosSdkPath(.{ .name = "b", .repo = c[0], .version = c[1] }));
}

test "of: identified by repo in any spelling, never by name" {
    try std.testing.expectEqual(Backend.bgfx, of(.{ .name = "x", .repo = "https://github.com/labelle-toolkit/labelle-bgfx.git", .version = "1.0.0" }).?);
    try std.testing.expect(of(.{ .name = "bgfx", .repo = "github.com/acme/bgfx", .version = "1.0.0" }) == null);
    try std.testing.expect(of(.{ .name = "bgfx", .repo = "local:../labelle-bgfx", .version = "" }) == null);
}
