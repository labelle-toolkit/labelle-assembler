//! When a build honours `LABELLE_SDL2_LIB`, the dir holding the SDL2 MinGW
//! import lib (`libSDL2.dll.a`) that `labelle` provisions on a Windows host.
//! One rule for every SDL2 reader in this repo: the sokol backend's
//! build.zig and the gamepad sim's build.zig both reach it through
//! `@import("labelle_sdl_gamepad").sdl2_env`. Same rule as labelle-sdl#20,
//! labelle-raylib#27 and labelle-bgfx#263 (Epic labelle-sdl#21).
const std = @import("std");

/// The OS + CPU architecture of a build target or of the build host.
pub const Platform = struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,

    pub fn of(t: std.Target) Platform {
        return .{ .os = t.os.tag, .arch = t.cpu.arch };
    }
};

/// Whether `LABELLE_SDL2_LIB` is in play: a Windows target built on a
/// Windows host of the same CPU architecture. The value names a host
/// directory (what `labelle` provisions is the host's x86_64 SDL2), so a
/// cross-OS build, or an x86_64 host building for `aarch64-windows-gnu`
/// (or x86), must not link against it.
pub fn honoursEnv(target: Platform, host: Platform) bool {
    return target.os == .windows and host.os == .windows and target.arch == host.arch;
}

/// The `LABELLE_SDL2_LIB` value to add as a library path for `target`, or
/// null when the variable is not in play (see `honoursEnv`), unset or empty.
/// Reads the environment only when the rule allows it.
/// `b.graph.poisonCache()` is called first, as labelle-sdl does: the
/// configure cache is not keyed on the environment.
pub fn libDir(b: *std.Build, target: std.Target, host: std.Target) ?[]const u8 {
    const t = Platform.of(target);
    const h = Platform.of(host);
    if (!honoursEnv(t, h)) return null;
    b.graph.poisonCache();
    return pickLibDir(t, h, b.graph.environ_map.get("LABELLE_SDL2_LIB"));
}

/// The pure half of `libDir`: `env_value` is `LABELLE_SDL2_LIB` (null when
/// unset). Returns it only when the rule allows it and it is non-empty.
pub fn pickLibDir(target: Platform, host: Platform, env_value: ?[]const u8) ?[]const u8 {
    if (!honoursEnv(target, host)) return null;
    const p = env_value orelse return null;
    if (p.len == 0) return null;
    return p;
}

// ── Tests ────────────────────────────────────────────────────────────

const win64: Platform = .{ .os = .windows, .arch = .x86_64 };

test "honoursEnv: Windows target on a Windows host of the same arch" {
    try std.testing.expect(honoursEnv(win64, win64));
    const win_arm: Platform = .{ .os = .windows, .arch = .aarch64 };
    try std.testing.expect(honoursEnv(win_arm, win_arm));
}

test "honoursEnv: non-Windows host or target ignores the env var" {
    const linux64: Platform = .{ .os = .linux, .arch = .x86_64 };
    const mac_arm: Platform = .{ .os = .macos, .arch = .aarch64 };
    try std.testing.expect(!honoursEnv(linux64, linux64));
    try std.testing.expect(!honoursEnv(mac_arm, mac_arm));
    // Cross-OS: the host path means nothing for the target.
    try std.testing.expect(!honoursEnv(win64, linux64));
    try std.testing.expect(!honoursEnv(linux64, win64));
    try std.testing.expect(!honoursEnv(win64, mac_arm));
}

test "honoursEnv: same-OS cross-arch Windows builds ignore the env var" {
    const win_arm: Platform = .{ .os = .windows, .arch = .aarch64 };
    const win32: Platform = .{ .os = .windows, .arch = .x86 };
    // An x86_64 host's MinGW lib dir would hand the linker an x86_64 import
    // lib for an aarch64 (or x86) target.
    try std.testing.expect(!honoursEnv(win_arm, win64));
    try std.testing.expect(!honoursEnv(win32, win64));
    try std.testing.expect(!honoursEnv(win64, win_arm));
}

test "pickLibDir: passes the value through only when it is in play" {
    const win_arm: Platform = .{ .os = .windows, .arch = .aarch64 };
    const linux64: Platform = .{ .os = .linux, .arch = .x86_64 };
    try std.testing.expectEqualStrings("C:\\sdl2\\lib", pickLibDir(win64, win64, "C:\\sdl2\\lib").?);
    try std.testing.expect(pickLibDir(win64, win64, null) == null);
    try std.testing.expect(pickLibDir(win64, win64, "") == null);
    try std.testing.expect(pickLibDir(win_arm, win64, "C:/sdl2/lib") == null);
    try std.testing.expect(pickLibDir(win64, linux64, "/x/lib") == null);
    try std.testing.expect(pickLibDir(linux64, linux64, "/x/lib") == null);
}

test "Platform.of: takes the OS tag and CPU arch of a target" {
    const p = Platform.of(@import("builtin").target);
    try std.testing.expectEqual(@import("builtin").os.tag, p.os);
    try std.testing.expectEqual(@import("builtin").cpu.arch, p.arch);
}
