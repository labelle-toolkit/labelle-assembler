//! wgpu web build hook — TEST FIXTURE for `backends/wgpu_v2web`.
//!
//! The generated wasm build.zig `@import`s this file (staged beside it as
//! `backend_build_hook.zig`) and calls `post_wire`, which owns the emcc link
//! and the web install/run wiring, the same contract as labelle-bgfx and the
//! raylib fixture hook. Desktop is fully declarative and never calls the hook.
//! Like every backend hook it imports only `std`: the provider package is not
//! visible from the generated root package.
//!
//! What differs from the GL backends is the emcc settings: WebGPU instead of
//! WebGL, and no backend archive (the wasm entry declares no artifacts), so
//! emcc links the game's static lib alone. The assembler compiles this file
//! as a test target, which typechecks `post_wire`/`emLinkStep` against the
//! real `std.Build` API.

const std = @import("std");

/// Matches `manifest_v2.HOOK_ABI_VERSION`.
pub const HOOK_ABI_VERSION: u8 = 2;

/// Mirrors `config.Platform`. Only desktop and wasm are declared.
pub const Platform = enum { desktop, ios, android, wasm };

/// Kept structurally in sync with `manifest_v2.HookContext`.
pub const HookContext = struct {
    manifest_version: u8,
    backend_dep: *std.Build.Dependency,
    root_module: *std.Build.Module,
    root_artifact: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    platform: Platform,
    ios_sdk_path: ?[]const u8,
    android_target_sdk: ?u32,
    editor_preview: bool = false,
    wasm_threads: bool = false,
};

/// Browser WebGPU through Emscripten's `emdawnwebgpu` port, as
/// labelle-wgpu's web hook links it (the port needs emcc >= 4.0.10; the
/// assembler's emsdk pin is 4.0.23).
pub const wasm_webgpu_arg = "--use-port=emdawnwebgpu";
pub const wasm_default_to_cxx_arg = "-sDEFAULT_TO_CXX=1";
pub const wasm_allow_memory_growth_arg = "-sALLOW_MEMORY_GROWTH=1";
pub const wasm_stack_size_arg = "-sSTACK_SIZE=524288";
pub const wasm_pthread_arg = "-pthread";

/// The emcc `-O` flag for the Zig optimize mode.
pub fn emccOptArg(optimize: std.lang.Optimize) []const u8 {
    return switch (optimize) {
        .debug => "-Og",
        .small => "-Oz",
        .safe, .fast => "-O3",
    };
}

/// The emcc under an external `EMSDK` (the web provider's managed or
/// inherited toolchain, the one the generated `ensureEmsdkActivated`
/// preflight accepts), or null to fall back to the emsdk build dependency.
/// Same rule as labelle-wgpu's `emToolPath` and labelle-bgfx's
/// `emsdk_source.resolve` (labelle-assembler#787): `EMSDK` must be installed
/// (`upstream/emscripten/<emcc_name>`, `emcc.bat` on a Windows host) AND
/// activated (`.emscripten`; the real hooks pin EM_CONFIG to it and ignore
/// an EM_CONFIG from the environment). `exists` is injected so the decision
/// is testable without a filesystem.
pub fn externalEmcc(
    a: std.mem.Allocator,
    emsdk_env: ?[]const u8,
    emcc_name: []const u8,
    context: anytype,
    exists: *const fn (@TypeOf(context), []const u8) bool,
) !?[]const u8 {
    const root = emsdk_env orelse return null;
    if (root.len == 0) return null;
    const em_config = try std.fs.path.join(a, &.{ root, ".emscripten" });
    defer a.free(em_config);
    if (!exists(context, em_config)) return null;
    const path = try std.fs.path.join(a, &.{ root, "upstream", "emscripten", emcc_name });
    if (exists(context, path)) return path;
    a.free(path);
    return null;
}

/// The host's emcc wrapper: `emcc.bat` on Windows, else `emcc`.
fn emccName() []const u8 {
    return if (@import("builtin").os.tag == .windows) "emcc.bat" else "emcc";
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

pub const EmLinkOptions = struct {
    optimize: std.lang.Optimize,
    /// The game, compiled to the static lib emcc links.
    lib_main: *std.Build.Step.Compile,
    threads: bool = false,
};

/// emcc: a valid `EMSDK`'s (see `externalEmcc`), else the one
/// in the emsdk build dependency (a LAZY root build dep in the manifest:
/// null until Zig has fetched it, after which the build is re-run).
fn emccPath(b: *std.Build) ?std.Build.LazyPath {
    // The environment is not part of Zig 0.17's configure cache key.
    b.graph.poisonCache();
    const env = b.graph.environ_map.get("EMSDK");
    if (externalEmcc(b.allocator, env, emccName(), b.graph.io, fileExists) catch @panic("OOM")) |path|
        return .{ .cwd_relative = path };
    const emsdk = b.lazyDependency("emsdk", .{}) orelse return null;
    return emsdk.path("upstream/emscripten/emcc");
}

/// The emcc link: `lib_main` into `<name>.html`/`.wasm`/`.js`, installed
/// under `web/`. Returns the install step, or null while the lazy emsdk
/// dependency is still being fetched.
pub fn emLinkStep(b: *std.Build, options: EmLinkOptions) ?*std.Build.Step.InstallDir {
    const emcc_path = emccPath(b) orelse return null;
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addFileArg(emcc_path);
    emcc.addArg(emccOptArg(options.optimize));
    emcc.addArg(wasm_webgpu_arg);
    emcc.addArg(wasm_default_to_cxx_arg);
    emcc.addArg(wasm_allow_memory_growth_arg);
    emcc.addArg(wasm_stack_size_arg);
    if (options.threads) emcc.addArg(wasm_pthread_arg);
    emcc.addArtifactArg2(options.lib_main, .{});
    emcc.addArg("-o");
    const out_file = emcc.addOutputFileArg2(b.fmt("{s}.html", .{options.lib_main.name}), .{});

    const install = b.addInstallDirectory(.{
        .source_dir = out_file.dirname(),
        .install_dir = .prefix,
        .install_subdir = "web",
    });
    install.step.dependOn(&emcc.step);
    return install;
}

pub fn post_wire(b: *std.Build, ctx: HookContext) void {
    switch (ctx.platform) {
        .desktop => {},
        .wasm => {
            const install = emLinkStep(b, .{
                .optimize = ctx.optimize,
                .lib_main = ctx.root_artifact,
                .threads = ctx.wasm_threads,
            }) orelse return;
            b.getInstallStep().dependOn(&install.step);
            const run_step = b.step("run", "Serve WASM build");
            run_step.dependOn(&install.step);
        },
        .ios, .android => @panic("wgpu backend has no android/ios platform"),
    }
}

const testing = std.testing;

test "HOOK_ABI_VERSION matches manifest_v2" {
    try testing.expectEqual(@as(u8, 2), HOOK_ABI_VERSION);
}

test "an external EMSDK wins only when installed and activated (#787)" {
    const Fake = struct {
        present: []const []const u8,
        fn exists(self: @This(), path: []const u8) bool {
            for (self.present) |p| if (std.mem.eql(u8, p, path)) return true;
            return false;
        }
    };
    const a = testing.allocator;
    const emcc = try std.fs.path.join(a, &.{ "/e", "upstream", "emscripten", "emcc" });
    defer a.free(emcc);
    const emcc_bat = try std.fs.path.join(a, &.{ "/e", "upstream", "emscripten", "emcc.bat" });
    defer a.free(emcc_bat);
    const em_config = try std.fs.path.join(a, &.{ "/e", ".emscripten" });
    defer a.free(em_config);
    const valid: Fake = .{ .present = &.{ emcc, em_config } };
    try testing.expectEqual(@as(?[]const u8, null), try externalEmcc(a, null, "emcc", valid, Fake.exists));
    try testing.expectEqual(@as(?[]const u8, null), try externalEmcc(a, "", "emcc", valid, Fake.exists));
    // Installed but not activated, or activated but not installed: dependency.
    try testing.expectEqual(@as(?[]const u8, null), try externalEmcc(a, "/e", "emcc", Fake{ .present = &.{emcc} }, Fake.exists));
    try testing.expectEqual(@as(?[]const u8, null), try externalEmcc(a, "/e", "emcc", Fake{ .present = &.{em_config} }, Fake.exists));
    const got = (try externalEmcc(a, "/e", "emcc", valid, Fake.exists)).?;
    defer a.free(got);
    try testing.expectEqualStrings(emcc, got);
    // The host wrapper is probed: emcc.bat on Windows.
    const win: Fake = .{ .present = &.{ emcc_bat, em_config } };
    const got_bat = (try externalEmcc(a, "/e", "emcc.bat", win, Fake.exists)).?;
    defer a.free(got_bat);
    try testing.expectEqualStrings(emcc_bat, got_bat);
    try testing.expectEqual(@as(?[]const u8, null), try externalEmcc(a, "/e", "emcc", win, Fake.exists));
}

test "emcc links WebGPU, not WebGL" {
    try testing.expectEqualStrings("--use-port=emdawnwebgpu", wasm_webgpu_arg);
    try testing.expectEqualStrings("-Og", emccOptArg(.debug));
    try testing.expectEqualStrings("-Oz", emccOptArg(.small));
    try testing.expectEqualStrings("-O3", emccOptArg(.fast));
}
