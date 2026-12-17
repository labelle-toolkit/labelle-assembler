const std = @import("std");

const backend_build_hook = @import("backend_build_hook.zig");

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});

    // WASM/Emscripten: a STATIC wasm32-emscripten target (design §3 — a
    // fixed .triple, so NO resolve_target hook; the target resolves here).
    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .emscripten,
    });

    const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
    const core_mod = core_dep.module("labelle-core");

    const gfx_dep = b.dependency("labelle_gfx", .{ .target = target, .optimize = optimize });
    const gfx_mod = gfx_dep.module("labelle-gfx");

    const engine_dep = b.dependency("engine", .{ .target = target, .optimize = optimize });
    const engine_mod = engine_dep.module("engine");

    // `game` module — local shim (game.zig) re-exporting engine's `Game`
    // and `EntityId` so generated flow files at `scripts/flows/*.zig`
    // can `@import("game")`. See labelle-assembler#116.
    const game_mod = b.createModule(.{
        .root_source_file = b.path("game.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "labelle-engine", .module = engine_mod },
        },
    });

    const backend_dep = b.dependency("labelle_bgfx", .{ .target = target, .optimize = optimize, .gui_enabled = false });
    const backend_gfx = backend_dep.module("gfx");
    const backend_input = backend_dep.module("input");
    const backend_audio = backend_dep.module("audio");
    const backend_window = backend_dep.module("window");
    const bgfx = backend_dep.artifact("bgfx");

    // Generic core+gfx-diamond unification (design §5) — the loop form of
    // the per-site overrideImport diamond (golden cell, not the desktop
    // byte-anchor's unrolled form). Rooted at each imported provider.
    var core_diamond_visited: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    unifyCoreDiamond(b.allocator, gfx_mod, core_mod, gfx_mod, &core_diamond_visited);
    unifyCoreDiamond(b.allocator, engine_mod, core_mod, gfx_mod, &core_diamond_visited);
    unifyCoreDiamond(b.allocator, backend_gfx, core_mod, gfx_mod, &core_diamond_visited);
    unifyCoreDiamond(b.allocator, backend_input, core_mod, gfx_mod, &core_diamond_visited);
    unifyCoreDiamond(b.allocator, backend_audio, core_mod, gfx_mod, &core_diamond_visited);
    unifyCoreDiamond(b.allocator, backend_window, core_mod, gfx_mod, &core_diamond_visited);
    const wasm = b.addLibrary(.{
        .name = "game",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            // Inherited by the web provider's threaded and fallback builds.
            // Unset preserves Zig's default; this does not change runtime safety.
            .strip = strip: {
                // Zig 0.17 caches the configure phase and the environment is not
                // part of its key: without this a changed value would be ignored.
                b.graph.poisonCache();
                const value = b.graph.environ_map.get("LABELLE_WASM_STRIP") orelse break :strip null;
                if (std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true")) break :strip true;
                if (std.mem.eql(u8, value, "0") or std.mem.eql(u8, value, "false")) break :strip false;
                std.debug.panic("LABELLE_WASM_STRIP must be 1, 0, true or false", .{});
            },
            .imports = &.{
                .{ .name = "labelle-core", .module = core_mod },
                .{ .name = "labelle-gfx", .module = gfx_mod },
                .{ .name = "labelle-engine", .module = engine_mod },
                .{ .name = "backend_gfx", .module = backend_gfx },
                .{ .name = "backend_input", .module = backend_input },
                .{ .name = "backend_audio", .module = backend_audio },
                .{ .name = "backend_window", .module = backend_window },

                .{ .name = "game", .module = game_mod },

            },
        }),
    });

    ensureEmsdkActivated(b);
    wasm.root_module.linkLibrary(bgfx);

    // post_wire (design §4) — emcc link residual (c) + web install/run.
    backend_build_hook.post_wire(b, .{
        .manifest_version = 2,
        .backend_dep = backend_dep,
        .root_module = wasm.root_module,
        .root_artifact = wasm,
        .target = target,
        .optimize = optimize,
        .platform = .wasm,
        .ios_sdk_path = null,
        .android_target_sdk = null,
    });
}

/// Override a module import without leaking memory.
/// NOTE: Duplicated from .footer — each generated build.zig is standalone and
/// needs its own copy of this helper.
fn overrideImport(m: *std.Build.Module, name: []const u8, module: *std.Build.Module) void {
    const gop = m.import_table.getOrPut(m.owner.allocator, name) catch @panic("OOM");
    if (!gop.found_existing) {
        gop.key_ptr.* = name;
    }
    gop.value_ptr.* = module;
}


/// Generic core+gfx-diamond unification (labelle-assembler#453, design §5).
/// Replaces the hand-written per-backend `overrideImport` sites AND the fixed
/// `engine_mod ← gfx` edge AND `unifyGfxSubpackageCore`. Walks the provider
/// module graph; overrides any labelle-core import onto `core_mod` and any
/// labelle-gfx import onto `gfx_mod` (preserving the key spelling); recurses
/// otherwise. Idempotent, bounded by `visited`. Only rewrites keys already
/// present in an import_table, so it can never inject a dead import (the old
/// `if`-guards are subsumed) and never grows a table mid-iteration.
fn unifyCoreDiamond(
    gpa: std.mem.Allocator,
    root: *std.Build.Module,
    core_mod: *std.Build.Module,
    gfx_mod: *std.Build.Module,
    visited: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
) void {
    if (visited.contains(root)) return;
    visited.put(gpa, root, {}) catch @panic("OOM");
    var it = root.import_table.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        if (std.mem.eql(u8, key, "labelle-core") or std.mem.eql(u8, key, "labelle_core")) {
            overrideImport(root, key, core_mod);
        } else if (std.mem.eql(u8, key, "labelle-gfx") or std.mem.eql(u8, key, "labelle_gfx")) {
            overrideImport(root, key, gfx_mod);
        } else {
            unifyCoreDiamond(gpa, entry.value_ptr.*, core_mod, gfx_mod, visited);
        }
    }
}

/// Preflight (labelle-assembler#492): fail early with an actionable message if
/// the emsdk package's Emscripten toolchain has not been activated.
///
/// The emsdk package (`b.lazyDependency("emsdk", .{})`) is only the emsdk
/// *launcher* repo; `emcc`
/// under `upstream/emscripten/` does not exist until the toolchain is installed
/// and activated. Without this check the wasm build fails with an opaque
/// `...upstream/emscripten/emcc file_hash FileNotFound`.
fn ensureEmsdkActivated(b: *std.Build) void {
    const io = b.graph.io;
    // Reads `EMSDK` and probes the filesystem while build.zig runs. Zig
    // 0.17 caches the configure phase and neither is part of the cache
    // key, so the result must not be cached.
    b.graph.poisonCache();
    // Managed toolchain (labelle cli#283): a valid `EMSDK` is used by the
    // backend instead of the zig-pkg emsdk, so that one need not be
    // activated. Valid is labelle-bgfx's rule (`emsdk_source.resolve`,
    // labelle-assembler#787): installed (`upstream/emscripten/emcc`,
    // `emcc.bat` on a Windows host) AND activated (`.emscripten`, the
    // EM_CONFIG `emsdk activate` writes). The sysroot is not part of it: it
    // may live under `EM_CACHE` or still be cold, and the backend fills it
    // at configure time. Anything less falls through to the zig-pkg check,
    // as the backend falls back to the package then.
    // A Windows emsdk installs `emcc.bat` (and `.py`/`.ps1`), never an
    // extensionless `emcc`; a newer one may ship `emcc.exe` instead. Both
    // probes below accept any of the host's names.
    const emcc_names: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{ "emcc.bat", "emcc.exe" } else &.{"emcc"};
    if (b.graph.environ_map.get("EMSDK")) |emsdk_root| {
        if (emsdk_root.len != 0) {
            const em_config = b.pathJoin(&.{ emsdk_root, ".emscripten" });
            for (emcc_names) |emcc_name| {
                const managed_emcc = b.pathJoin(&.{ emsdk_root, "upstream", "emscripten", emcc_name });
                if (std.Io.Dir.cwd().access(io, managed_emcc, .{})) |_| {
                    if (std.Io.Dir.cwd().access(io, em_config, .{})) |_| return else |_| {}
                } else |_| {}
            }
        }
    }
    // `lazyDependency`, not `dependency`: the root zon may declare emsdk
    // lazy (labelle-assembler#823), which `dependency` panics on. On the
    // first configure it returns null and the build runner fetches the
    // package and re-runs build(); an eager entry resolves at once.
    const emsdk_dep = b.lazyDependency("emsdk", .{}) orelse return;
    // The package root is a `Cache.Path` (a directory handle plus a sub
    // path), not a string: probe through it so the answer does not
    // depend on the directory `zig build` was started from.
    const root = emsdk_dep.builder.root;
    const activated = for (emcc_names) |emcc_name| {
        if (root.access(io, b.pathJoin(&.{ "upstream", "emscripten", emcc_name }), .{})) |_| break true else |_| {}
    } else false;
    if (!activated) {
        std.debug.print(
            \\
            \\[labelle] Emscripten (emsdk) is fetched but not activated — the wasm
            \\build cannot find `emcc`. Download + activate the pinned toolchain once:
            \\
            \\    cd "{f}" && ./emsdk install latest && ./emsdk activate latest
            \\
            \\then re-run your `zig build` command. (labelle-assembler#492)
            \\
            \\
        , .{root});
        std.process.exit(1);
    }
}
