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

/// Emscripten's WebGPU bindings (the `webgpu.h` the backend calls into).
pub const wasm_webgpu_arg = "-sUSE_WEBGPU=1";
/// Adapter and device requests are asynchronous in the browser.
pub const wasm_asyncify_arg = "-sASYNCIFY";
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

pub const EmLinkOptions = struct {
    optimize: std.lang.Optimize,
    /// The game, compiled to the static lib emcc links.
    lib_main: *std.Build.Step.Compile,
    /// Resolved by the caller via `b.dependency("emsdk", .{})`.
    emsdk: *std.Build.Dependency,
    threads: bool = false,
};

/// The emcc link: `lib_main` into `<name>.html`/`.wasm`/`.js`, installed
/// under `web/`. Returns the install step.
pub fn emLinkStep(b: *std.Build, options: EmLinkOptions) *std.Build.Step.InstallDir {
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addFileArg(options.emsdk.path("upstream/emscripten/emcc"));
    emcc.addArg(emccOptArg(options.optimize));
    emcc.addArg(wasm_webgpu_arg);
    emcc.addArg(wasm_asyncify_arg);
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
                .emsdk = b.dependency("emsdk", .{}),
                .threads = ctx.wasm_threads,
            });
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

test "emcc links WebGPU, not WebGL" {
    try testing.expectEqualStrings("-sUSE_WEBGPU=1", wasm_webgpu_arg);
    try testing.expectEqualStrings("-Og", emccOptArg(.debug));
    try testing.expectEqualStrings("-Oz", emccOptArg(.small));
    try testing.expectEqualStrings("-O3", emccOptArg(.fast));
}
