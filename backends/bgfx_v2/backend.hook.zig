//! bgfx backend build hook (manifest-v2, epic #453 item 3, PR 10) — the DEDICATED
//! hook file the v2 manifest points at via `.build_hook = "backend.hook.zig"`
//! (design §3/§4). It is NOT bgfx's own `build.zig`: that file carries top-level
//! package-local imports (zbgfx/zglfw and the NDK-wiring helpers) resolvable only
//! inside the labelle_bgfx package build context — absent from the generated ROOT
//! package the assembler imports the hook into. So the hook makes NO package-local
//! import assumptions: it may `@import("std")` (and `@import("builtin")` for the
//! host tag) and take everything else through the hook context.
//!
//! ## Scope — bgfx is DESKTOP + ANDROID; only ANDROID is hook-bearing
//!
//! DESKTOP has no residual: it is fully declarative (the `bgfx` + `glfw` artifacts
//! are linked by the assembler from the manifest) and `.target = .native` resolves
//! without a hook, so the assembler never invokes this hook on a desktop build.
//! bgfx ships NO ios/wasm templates, so this hook has NO ios/wasm arms.
//!
//! ANDROID exercises BOTH hook phases:
//!
//!   * `resolve_target` — runs BEFORE any `b.dependency` and produces the android
//!     `ResolvedTarget` from `-Demulator`/`-Dandroid_arch` + host arch,
//!     reproducing the enum path's `header_android` target-resolution block
//!     (`build_zig.txt:690`-`719`). Names no backend, so it matches sokol's
//!     android resolver exactly (design §4 — the resolution logic is
//!     backend-agnostic).
//!   * `post_wire` — runs AFTER the generic module/artifact/system-lib wiring and
//!     supplies the bgfx-Android NDK residual (design §2 residual (a), the
//!     "non-declarative NDK ordering" the v1 manifest flagged): NDK sysroot
//!     detection + `addLibraryPath(usr/lib/<triple>/<api>)` on the `.so` root +
//!     `libc.txt` generation (reproduces `build_zig.txt:883`,`:905`-`916`). Unlike
//!     sokol, the bgfx C++ TUs (bgfx/bx/bimg) are NDK-sysroot-wired by the backend's
//!     OWN build.zig, so this hook does NOT `addSystemIncludePath` on the `bgfx`
//!     artifact — the residual is only the .so's per-API library path + libc.txt.
//!     The generic parts — `linkLibrary(bgfx)`, `linkSystemLibrary(...)`,
//!     `link_libc`, root-module `.pic` — are emitted declaratively by the assembler
//!     from the manifest, NOT here.
//!
//! The generated v2 android build.zig `@import`s this file (as a sibling
//! `backend_build_hook.zig`) and calls both phases; that import is the design's
//! "assembler imports the hook into the generated root package" (§3). Because the
//! whole v2 route is gated-dark (opt-in via the assembler's `backend_manifest_name`,
//! never set on the production `generate` path — §6), PR 10 exercises it only
//! through the golden-cell + hook gates, not a production android build.

const std = @import("std");
const builtin = @import("builtin");

/// Versioned with the hook ABI (design §4). Asserted `== HOOK_ABI_VERSION` by the
/// assembler before the hook is ever called; matches `manifest_v2.HOOK_ABI_VERSION`.
pub const HOOK_ABI_VERSION: u8 = 2;

/// The platform tag the hook branches on. Mirrors `config.Platform` structurally so
/// the hook needs no assembler import. bgfx supports only desktop + android; the
/// ios/wasm variants exist for `HookContext` shape-compatibility with `manifest_v2`
/// and are never reached (bgfx declares no ios/wasm platform entry).
pub const Platform = enum { desktop, ios, android, wasm };

/// Error surface for the pure decision helpers (so they stay unit-testable without a
/// live `*std.Build` and without an uncatchable `@panic`). The `resolve_target` /
/// `post_wire` entry points turn these into a `@panic` at the call site — a
/// misconfiguration is a hard build error, not a recoverable one — but the
/// underlying logic is exercised through the error return in tests.
pub const HookError = error{
    /// `-Dandroid_arch=<v>` was neither arm64/aarch64 nor x86_64/x64.
    InvalidAndroidArch,
    /// `ctx.android_target_sdk` was null on an Android build. The assembler MUST
    /// populate it (from `cfg.android.target_sdk_version`, always a concrete value)
    /// — a null is an assembler bug, and a silent `orelse 34` would emit a wrong
    /// `usr/lib/<triple>/34` path while appearing to honor the user's
    /// `target_sdk_version` (design §4 review-correction #6). Hard error, never a
    /// default.
    AndroidTargetSdkRequired,
};

// ── resolve_target (design §4) — runs BEFORE any b.dependency ──────────────

/// What the pre-dependency `resolve_target` phase returns: the `ResolvedTarget`
/// every subsequent `b.dependency` (backend + plugins) consumes. bgfx has no iOS
/// target, so `ios_sdk_path` is always null (kept for `manifest_v2` shape parity).
pub const ResolvedTargetInfo = struct {
    target: std.Build.ResolvedTarget,
    ios_sdk_path: ?[]const u8 = null,
};

/// Context handed to `resolve_target`. Only the platform is needed today; kept a
/// struct so future fields are additive.
pub const ResolveContext = struct {
    platform: Platform,
};

/// PURE arch selection — the testable core of the android target resolution
/// (`build_zig.txt:703`-`713`). `-Dandroid_arch` wins when set (arm64|x86_64);
/// otherwise `-Demulator` picks the host-matching arch (arm64 on Apple Silicon,
/// x86_64 on Intel); otherwise arm64. Backend-agnostic — identical to sokol's.
pub fn selectAndroidArch(
    host_arch: std.Target.Cpu.Arch,
    emulator_mode: bool,
    arch_opt: ?[]const u8,
) HookError!std.Target.Cpu.Arch {
    if (arch_opt) |name| {
        if (std.mem.eql(u8, name, "arm64") or std.mem.eql(u8, name, "aarch64")) return .aarch64;
        if (std.mem.eql(u8, name, "x86_64") or std.mem.eql(u8, name, "x64")) return .x86_64;
        return HookError.InvalidAndroidArch;
    }
    const emulator_arch: std.Target.Cpu.Arch = switch (host_arch) {
        .aarch64 => .aarch64,
        else => .x86_64,
    };
    return if (emulator_mode) emulator_arch else .aarch64;
}

/// PURE NDK triple mapping (`build_zig.txt:722`-`726`). The `usr/lib/<triple>/<api>`
/// NDK path is keyed by this.
pub fn ndkArchTriple(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        // resolve_target only ever produces the two arches above; a third would be
        // an assembler bug, not a user error.
        else => "aarch64-linux-android",
    };
}

/// Produce the android `ResolvedTarget`. Reproduces `build_zig.txt:690`-`719`.
/// Runs before any `b.dependency`, so it constructs no graph nodes. bgfx has no
/// ios/wasm resolved target, so those platforms never reach this.
pub fn resolve_target(b: *std.Build, ctx: ResolveContext) ResolvedTargetInfo {
    switch (ctx.platform) {
        .android => {
            const emulator_mode = b.option(bool, "emulator", "Build for Android emulator (x86_64 on Intel Mac, arm64 on Apple Silicon)") orelse false;
            const android_arch_opt = b.option([]const u8, "android_arch", "Android target arch (arm64|x86_64). Overrides -Demulator when set.");
            const android_arch = selectAndroidArch(b.graph.host.result.cpu.arch, emulator_mode, android_arch_opt) catch {
                std.debug.print("build.zig: unknown -Dandroid_arch value (expected arm64 or x86_64)\n", .{});
                @panic("invalid android_arch");
            };
            return .{ .target = b.resolveTargetQuery(.{
                .cpu_arch = android_arch,
                .os_tag = .linux,
                .abi = .android,
            }) };
        },
        // desktop=.native resolves without a hook; bgfx has no ios/wasm platform.
        else => @panic("resolve_target: bgfx only resolves an android target"),
    }
}

// ── post_wire (design §4) — runs AFTER generic wiring ──────────────────────

/// `post_wire` context (design §4). Every field is valid because `post_wire` runs
/// strictly AFTER `b.dependency` and after the root lib is created. Kept
/// structurally in sync with `manifest_v2.HookContext`.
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
    /// Editor-preview build (labelle-studio Play mode, wasm only): the wasm
    /// arm keeps the `editor_*` exports alive in the emcc link. DEFAULTED so
    /// generated build.zigs that omit the field (every non-preview build)
    /// keep compiling; the assembler emits `.editor_preview = true` only on
    /// an editor-preview generation. Mirrors `manifest_v2.HookContext`.
    editor_preview: bool = false,
};

/// REQUIRED android SDK accessor — the testable enforcement of "no silent 34
/// default" (design §4 review-correction #6). Returns an error on null so the error
/// path is unit-testable; `post_wire` turns it into a `@panic`.
pub fn requireAndroidSdk(ctx: HookContext) HookError!u32 {
    return ctx.android_target_sdk orelse HookError.AndroidTargetSdkRequired;
}

/// PURE libc.txt body builder (`build_zig.txt:907`-`914`). Zig does not bundle
/// Android libc, so the generated `.so` build needs a `libc.txt` pointing the
/// compiler at the NDK sysroot. Takes pre-joined paths so it is unit-testable
/// without a `*std.Build`; `post_wire` joins the paths via `b.pathJoin` and calls
/// this. Caller owns the returned slice.
pub fn libcTxt(
    allocator: std.mem.Allocator,
    include_dir: []const u8,
    sys_include_dir: []const u8,
    crt_dir: []const u8,
) ![]u8 {
    return std.mem.concat(allocator, u8, &.{
        "include_dir=",     include_dir,           "\n",
        "sys_include_dir=", sys_include_dir,       "\n",
        "crt_dir=",         crt_dir,               "\n",
        "msvc_lib_dir=\n",  "kernel32_lib_dir=\n", "gcc_dir=\n",
    });
}

/// A candidate `$ANDROID_HOME/ndk/<name>` dir paired with whether its
/// `toolchains/llvm/prebuilt/<host>/sysroot` actually exists.
const NdkCandidate = struct { name: []const u8, has_sysroot: bool };

/// Pick the lexicographically-greatest NDK version dir that HAS a valid sysroot.
/// Validity is part of the selection (not an after-the-fact check on the greatest
/// dir), so a stray/partial install can't shadow an older valid NDK. Returns a
/// borrowed slice from `candidates` or null when none valid.
fn selectGreatestValidNdk(candidates: []const NdkCandidate) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (candidates) |c| {
        if (!c.has_sysroot) continue;
        if (best) |prev| {
            if (std.mem.order(u8, c.name, prev) == .gt) best = c.name;
        } else {
            best = c.name;
        }
    }
    return best;
}

fn ndkHostTag() []const u8 {
    return switch (builtin.target.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
}

/// Detect the Android NDK sysroot. Copied verbatim from the enum path's
/// `header_android` (`build_zig.txt:632`-`676`) so the residual behaves identically
/// — env lookups go through `b.graph.environ_map`, FS probes through
/// `std.Io.Dir.cwd().access(io, ...)` (Zig 0.16 removed the older APIs, #144).
fn getAndroidNdkSysroot(b: *std.Build) ?[]const u8 {
    const io = b.graph.io;
    // Reads the environment and probes the host filesystem while build.zig
    // runs. Zig 0.17 caches the configure phase and neither is part of the
    // cache key, so the result must not be cached.
    b.graph.poisonCache();
    if (b.graph.environ_map.get("ANDROID_NDK_HOME")) |ndk_home| {
        const sysroot = b.pathJoin(&.{ ndk_home, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
        if (std.Io.Dir.cwd().access(io, sysroot, .{})) |_| {
            return sysroot;
        } else |_| {}
    }
    if (b.graph.environ_map.get("ANDROID_HOME")) |home| {
        const ndk_dir = b.pathJoin(&.{ home, "ndk" });
        var dir = std.Io.Dir.cwd().openDir(io, ndk_dir, .{ .iterate = true }) catch return null;
        defer dir.close(io);
        var candidates: std.ArrayList(NdkCandidate) = .empty;
        defer {
            for (candidates.items) |c| b.allocator.free(c.name);
            candidates.deinit(b.allocator);
        }
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const name = b.allocator.dupe(u8, entry.name) catch continue;
            const sysroot = b.pathJoin(&.{ ndk_dir, name, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
            const has_sysroot = if (std.Io.Dir.cwd().access(io, sysroot, .{})) |_| true else |_| false;
            candidates.append(b.allocator, .{ .name = name, .has_sysroot = has_sysroot }) catch {
                b.allocator.free(name);
                continue;
            };
        }
        if (selectGreatestValidNdk(candidates.items)) |version| {
            return b.pathJoin(&.{ ndk_dir, version, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
        }
    }
    return null;
}

// ── wasm emcc residual — the emLinkStep reconstruction (labelle-bgfx#8) ─────
// The hook is std-only and cannot import the provider package, so the emcc link
// step is reconstructed from ONLY `std.Build` + the emsdk dependency (resolved
// via `b.dependency("emsdk", .{})`). bgfx creates its own WebGL2 context (no GLFW
// emulation, no asyncify), so the flag set is WebGL2 + the GL proc-address helper
// + memory-growth/stack.

pub const wasm_stack_size_arg = "-sSTACK_SIZE=524288";
pub const wasm_allow_memory_growth_arg = "-sALLOW_MEMORY_GROWTH=1";
pub const wasm_min_webgl_arg = "-sMIN_WEBGL_VERSION=2";
pub const wasm_max_webgl_arg = "-sMAX_WEBGL_VERSION=2";
pub const wasm_gl_get_proc_address_arg = "-sGL_ENABLE_GET_PROC_ADDRESS=1";

/// Editor-preview exports (labelle-studio Play mode). `-sEXPORTED_FUNCTIONS`
/// REPLACES emcc's default export list, so `_main` MUST be first — dropping it
/// leaves the module without an entry point. `HEAPU8` in the runtime methods is
/// required with ALLOW_MEMORY_GROWTH on emcc 4.x (the view is re-created after
/// growth; without exporting it the editor's JS reads a detached buffer). Added
/// ONLY when `editor_preview` is set: emcc hard-errors on exported symbols that
/// don't exist ("wasm-ld: error: symbol exported via --export not found",
/// verified on emcc 4.0.x), and the `editor_*` symbols only exist when the
/// generated main binds `engine.editor_api`.
///
/// Contract v1.1 appends `_editor_set_state` (the engine-side digest gains
/// `"state"`); appended LAST so the v1.0 prefix stays stable. Mirrors the
/// shipped labelle-bgfx hook (0.6.3).
pub const wasm_editor_exported_functions_arg =
    "-sEXPORTED_FUNCTIONS=_main,_editor_alloc,_editor_free,_editor_pause,_editor_step," ++
    "_editor_set_scene,_editor_load_scene,_editor_set_entity_position,_editor_pick," ++
    "_editor_scene_digest,_editor_set_camera,_editor_release_camera,_editor_set_state";
pub const wasm_editor_exported_runtime_methods_arg =
    "-sEXPORTED_RUNTIME_METHODS=ccall,cwrap,HEAPU8";

// ── WASM link optimization, independent of Zig's optimize mode ─────────────
//
// Same setting as labelle-bgfx's hook (labelle-bgfx#208). The emcc `-O` level
// used to follow `-Doptimize` alone; `LABELLE_WASM_LINK_OPT` (or
// `-Dwasm_link_opt`, which wins) picks it independently, so CI/preview builds
// can link at `-O1`. Only the `-O` flag changes: assertions, SAFE_HEAP/stack
// checks and every backend setting still follow the Zig mode. Unset or
// `default` keeps the previous link line byte for byte.

/// The emcc link optimization level. `default` is the Zig-mode mapping.
pub const WasmLinkOpt = enum { default, O0, O1, O2, O3, Os, Oz };
pub const wasm_link_opt_env = "LABELLE_WASM_LINK_OPT";
pub const wasm_link_opt_option = "wasm_link_opt";

/// Null/empty/whitespace is `default`; otherwise an exact `WasmLinkOpt` tag.
pub fn parseWasmLinkOpt(value: ?[]const u8) error{InvalidWasmLinkOpt}!WasmLinkOpt {
    const raw = value orelse return .default;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .default;
    return std.meta.stringToEnum(WasmLinkOpt, trimmed) orelse error.InvalidWasmLinkOpt;
}

/// The emcc `-O` flag: `link_opt` verbatim, or the Zig-mode mapping (Debug
/// `-Og`, ReleaseSmall `-Oz`, ReleaseSafe/ReleaseFast `-O3`).
pub fn emccOptArg(optimize: std.lang.Optimize, link_opt: WasmLinkOpt) []const u8 {
    return switch (link_opt) {
        .default => switch (optimize) {
            .debug => "-Og",
            .small => "-Oz",
            .safe, .fast => "-O3",
        },
        .O0 => "-O0",
        .O1 => "-O1",
        .O2 => "-O2",
        .O3 => "-O3",
        .Os => "-Os",
        .Oz => "-Oz",
    };
}

/// The optimization + safety args, in the pre-#208 link-line order. Debug:
/// `<-O> -sSAFE_HEAP=1 -sSTACK_OVERFLOW_CHECK=1`; otherwise
/// `-sASSERTIONS=<1 ReleaseSafe | 0> <-O>` (Emscripten defaults assertions
/// off at -O1+, so ReleaseSafe sets them explicitly).
pub fn emccOptimizeArgs(optimize: std.lang.Optimize, link_opt: WasmLinkOpt) EmccOptimizeArgs {
    const o = emccOptArg(optimize, link_opt);
    return switch (optimize) {
        .debug => .{ .buf = .{ o, "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1" }, .len = 3 },
        .safe => .{ .buf = .{ "-sASSERTIONS=1", o, "" }, .len = 2 },
        .fast, .small => .{ .buf = .{ "-sASSERTIONS=0", o, "" }, .len = 2 },
    };
}

pub const EmccOptimizeArgs = struct {
    buf: [3][]const u8,
    len: usize,
    pub fn slice(self: *const EmccOptimizeArgs) []const []const u8 {
        return self.buf[0..self.len];
    }
};

/// `-Dwasm_link_opt` if given, else `LABELLE_WASM_LINK_OPT`, else `default`.
/// Declares the build option on `b`: call once per builder (`post_wire`).
pub fn resolveWasmLinkOpt(b: *std.Build) WasmLinkOpt {
    const from_option = b.option(
        WasmLinkOpt,
        wasm_link_opt_option,
        "emcc link optimization, independent of -Doptimize (default: the -Doptimize mapping; O1 = fast CI/preview link). Overrides " ++ wasm_link_opt_env,
    );
    if (from_option) |v| return v;
    // The environment is not part of Zig 0.17's configure cache key.
    b.graph.poisonCache();
    return parseWasmLinkOpt(b.graph.environ_map.get(wasm_link_opt_env)) catch std.debug.panic(
        "{s}='{s}' is not a WASM link level; use one of default, O0, O1, O2, O3, Os, Oz",
        .{ wasm_link_opt_env, b.graph.environ_map.get(wasm_link_opt_env).? },
    );
}

/// Options for `emLinkStep` — the subset of emcc options the wasm residual sets.
/// Uses only `std.Build`/`std.builtin` types so the hook stays provider-free.
pub const EmLinkOptions = struct {
    optimize: std.lang.Optimize,
    /// emcc link optimization (`WasmLinkOpt`, labelle-bgfx#208). `default`
    /// keeps the `-Doptimize` mapping; `post_wire` resolves it.
    link_opt: WasmLinkOpt = .default,
    /// The Zig code compiled to a static lib that emcc links into the module.
    /// `emLinkStep` walks its transitive compile-dependency set (element 0 IS
    /// `lib_main`) so emcc also receives bgfx/bx/bimg AND any sibling archives
    /// in the game's link graph — the GUI bridge (bgfx_imgui_bridge + cimgui_clib)
    /// and plugin C libs — not just bgfx's own subtree.
    lib_main: *std.Build.Step.Compile,
    /// The bgfx C++ archive (`backend_dep.artifact("bgfx")`, compiled for
    /// wasm32-emscripten by the apotema/zbgfx fork). Retained for callers/context;
    /// its subtree is already covered by walking `lib_main`'s graph.
    lib_backend: *std.Build.Step.Compile,
    /// The emsdk dependency, resolved by the caller via `b.dependency("emsdk", .{})`.
    emsdk: *std.Build.Dependency,
    /// Editor-preview build: add the `editor_*` export args (see
    /// `wasm_editor_exported_functions_arg`). Threaded from
    /// `HookContext.editor_preview` by `post_wire`.
    editor_preview: bool = false,
};

fn emTool(b: *std.Build, emsdk: *std.Build.Dependency, tool: []const u8) std.Build.LazyPath {
    return emsdk.path(b.fmt("upstream/emscripten/{s}", .{tool}));
}

/// Reconstruction of the emcc link step using only `std.Build` + the emsdk
/// dependency (mirrors raylib's hook). Builds the `emcc` shell-out that links
/// `lib_main` + the `bgfx` archive into the `.html`/`.wasm`/`.js` module and
/// installs them under `web/`. Returns the install step so the caller can wire it
/// into `b.getInstallStep()` + the run step.
pub fn emLinkStep(b: *std.Build, options: EmLinkOptions) *std.Build.Step.InstallDir {
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addFileArg(emTool(b, options.emsdk, "emcc"));
    // Optimization + safety flags. The `-O` level follows `link_opt`
    // (LABELLE_WASM_LINK_OPT, labelle-bgfx#208) when set; the safety flags
    // always follow the Zig mode.
    const opt_args = emccOptimizeArgs(options.optimize, options.link_opt);
    emcc.addArgs(opt_args.slice());
    emcc.addArg(wasm_min_webgl_arg);
    emcc.addArg(wasm_max_webgl_arg);
    emcc.addArg(wasm_gl_get_proc_address_arg);
    emcc.addArg(wasm_allow_memory_growth_arg);
    emcc.addArg(wasm_stack_size_arg);
    // Editor preview (labelle-studio Play mode): keep the `editor_*` exports
    // + the ccall/cwrap/HEAPU8 runtime methods alive so the browser editor
    // can drive the running game. Conditional — see the arg docs above for
    // why unconditional emission would hard-fail every non-preview link.
    if (options.editor_preview) {
        emcc.addArg(wasm_editor_exported_functions_arg);
        emcc.addArg(wasm_editor_exported_runtime_methods_arg);
    }
    // EVERY static lib reachable from the game's link graph (element 0 IS lib_main
    // itself): the game, bgfx/bx/bimg, AND any GUI bridge (bgfx_imgui_bridge +
    // its cimgui_clib) or plugin C libs the game links. Walking lib_backend would
    // catch only bgfx's subtree and leave siblings (e.g. the imgui bridge)
    // undefined at link. Mirrors the sokol backend's emLinkStep.
    for (options.lib_main.getCompileDependencies(false)) |dep| {
        if (dep.kind == .lib) emcc.addArtifactArg2(dep, .{});
    }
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

/// Runs AFTER the generic module/artifact/system-lib wiring, to supply the residual
/// the manifest cannot express statically (design §2 residual (a) — the bgfx-Android
/// NDK ordering). DESKTOP is empty (fully declarative — no residual). ANDROID adds
/// the NDK per-API library path + libc.txt on the `.so` root (the generic parts —
/// `linkLibrary`, `linkSystemLibrary`, `link_libc`, root `.pic` — are emitted
/// declaratively by the assembler from the manifest, NOT here). Unlike sokol there
/// is NO `addSystemIncludePath` on the artifact: the bgfx/bx/bimg C++ TUs are
/// NDK-sysroot-wired by the backend's own build.zig. WASM does the Emscripten emcc
/// link step + install/run wiring (labelle-bgfx#8). bgfx has no ios platform, so
/// that arm is unreachable.
pub fn post_wire(b: *std.Build, ctx: HookContext) void {
    switch (ctx.platform) {
        .desktop => {}, // fully declarative — no residual
        .android => {
            const sysroot = getAndroidNdkSysroot(b) orelse
                @panic("Could not find Android NDK. Set ANDROID_NDK_HOME or ANDROID_HOME.");
            // REQUIRED — no `orelse 34` fallback (design §4 review-correction #6).
            const api = requireAndroidSdk(ctx) catch
                @panic("android_target_sdk must be populated for Android builds");
            const triple = ndkArchTriple(ctx.target.result.cpu.arch);
            const api_str = b.fmt("{d}", .{api});

            const include_dir = b.pathJoin(&.{ sysroot, "usr/include" });
            const sys_include_dir = b.pathJoin(&.{ sysroot, "usr/include", triple });
            const crt_dir = b.pathJoin(&.{ sysroot, "usr/lib", triple, api_str });

            // Per-API NDK library path + libc.txt on the .so root
            // (`build_zig.txt:883`,`:905`-`916`). The bgfx artifact's C++ TUs are
            // already NDK-wired by the backend build.zig, so — unlike sokol — no
            // `addSystemIncludePath` on the artifact here.
            ctx.root_artifact.root_module.addLibraryPath(b.graph.cwdRelativePath(crt_dir));
            const libc_content = libcTxt(b.allocator, include_dir, sys_include_dir, crt_dir) catch @panic("OOM");
            const android_libc = b.addWriteFiles();
            ctx.root_artifact.setLibCFile(android_libc.add("android-libc.txt", libc_content));
        },
        .wasm => {
            // The Emscripten emcc link step + install/run wiring. emsdk is resolved
            // via `b.dependency` — declared as a root build dep by the manifest's
            // `.root_build_deps`. The declarative `linkLibrary(bgfx)` is emitted by
            // the assembler BEFORE this call, so the bgfx archive (compiled for
            // wasm32-emscripten by the apotema/zbgfx fork) is reachable via the
            // backend dep. `emLinkStep` walks the GAME's transitive libs
            // (lib_main + bgfx+bx+bimg + any GUI bridge / plugin C archives) and
            // hands them all to emcc.
            const emsdk = b.dependency("emsdk", .{});
            const bgfx_artifact = ctx.backend_dep.artifact("bgfx");
            const install = emLinkStep(b, .{
                .optimize = ctx.optimize,
                .link_opt = resolveWasmLinkOpt(b),
                .lib_main = ctx.root_artifact,
                .lib_backend = bgfx_artifact,
                .emsdk = emsdk,
                .editor_preview = ctx.editor_preview,
            });
            b.getInstallStep().dependOn(&install.step);
            const run_step = b.step("run", "Serve WASM build");
            run_step.dependOn(&install.step);
        },
        .ios => @panic("bgfx backend has no ios platform"),
    }
}

// ============================================================================
// Tests — the PURE residual/decision helpers (design §7 "run the hook").
//
// This file is compiled as a test target in the assembler's `build.zig`, which
// ALSO typechecks `resolve_target`/`post_wire` against the real `std.Build` API — a
// compile-level gate that a residual API call (addLibraryPath/setLibCFile/
// resolveTargetQuery/…) stays valid. The pure helpers below then assert the residual
// DECISIONS (arch selection, NDK triple, required-SDK enforcement, libc.txt body)
// without a live `*std.Build`.
// ============================================================================

const testing = std.testing;

test "HOOK_ABI_VERSION is 2 (matches manifest_v2)" {
    try testing.expectEqual(@as(u8, 2), HOOK_ABI_VERSION);
}

test "selectAndroidArch: explicit -Dandroid_arch wins (both spellings)" {
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, false, "arm64"));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, true, "aarch64"));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.aarch64, false, "x86_64"));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.aarch64, true, "x64"));
}

test "selectAndroidArch: emulator picks host arch; default is arm64" {
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.aarch64, true, null));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.x86_64, true, null));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.aarch64, false, null));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, false, null));
}

test "selectAndroidArch: unknown explicit arch is an error, not a silent default" {
    try testing.expectError(HookError.InvalidAndroidArch, selectAndroidArch(.aarch64, false, "riscv64"));
}

test "ndkArchTriple: the two resolvable arches map to the NDK triples" {
    try testing.expectEqualStrings("aarch64-linux-android", ndkArchTriple(.aarch64));
    try testing.expectEqualStrings("x86_64-linux-android", ndkArchTriple(.x86_64));
}

test "requireAndroidSdk: present value is returned; null is a hard error (no 34 default)" {
    const base: HookContext = .{
        .manifest_version = HOOK_ABI_VERSION,
        .backend_dep = undefined,
        .root_module = undefined,
        .root_artifact = undefined,
        .target = undefined,
        .optimize = .debug,
        .platform = .android,
        .ios_sdk_path = null,
        .android_target_sdk = 30,
    };
    try testing.expectEqual(@as(u32, 30), try requireAndroidSdk(base));

    var missing = base;
    missing.android_target_sdk = null;
    try testing.expectError(HookError.AndroidTargetSdkRequired, requireAndroidSdk(missing));
}

test "libcTxt: body points the compiler at the NDK sysroot (matches the enum block)" {
    const out = try libcTxt(
        testing.allocator,
        "/ndk/sysroot/usr/include",
        "/ndk/sysroot/usr/include/aarch64-linux-android",
        "/ndk/sysroot/usr/lib/aarch64-linux-android/34",
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "include_dir=/ndk/sysroot/usr/include\n" ++
            "sys_include_dir=/ndk/sysroot/usr/include/aarch64-linux-android\n" ++
            "crt_dir=/ndk/sysroot/usr/lib/aarch64-linux-android/34\n" ++
            "msvc_lib_dir=\n" ++
            "kernel32_lib_dir=\n" ++
            "gcc_dir=\n",
        out,
    );
}

test "editor-preview exports: _main first (the flag REPLACES the default export list)" {
    // Spike-proven: -sEXPORTED_FUNCTIONS replaces emcc's default exports, so a
    // list without _main strips the entry point from the module.
    try testing.expect(std.mem.startsWith(u8, wasm_editor_exported_functions_arg, "-sEXPORTED_FUNCTIONS=_main,"));
}

test "editor-preview exports: every editor_* contract symbol is in the list" {
    // Contract v1.1: `_editor_set_state` joins the v1.0 set (appended last).
    const contract = [_][]const u8{
        "_editor_alloc",               "_editor_free",
        "_editor_pause",               "_editor_step",
        "_editor_set_scene",           "_editor_load_scene",
        "_editor_set_entity_position", "_editor_pick",
        "_editor_scene_digest",        "_editor_set_camera",
        "_editor_release_camera",      "_editor_set_state",
    };
    for (contract) |sym| {
        try testing.expect(std.mem.indexOf(u8, wasm_editor_exported_functions_arg, sym) != null);
    }
    // ccall/cwrap for the JS driver; HEAPU8 required with ALLOW_MEMORY_GROWTH
    // on emcc 4.x (view re-created after growth).
    try testing.expectEqualStrings(
        "-sEXPORTED_RUNTIME_METHODS=ccall,cwrap,HEAPU8",
        wasm_editor_exported_runtime_methods_arg,
    );
}

test "editor-preview defaults OFF: a pre-preview HookContext/EmLinkOptions literal still coerces" {
    // Back-compat gate: generated build.zigs that predate the field (every
    // non-preview build) omit `.editor_preview` — the default must be false
    // in BOTH structs so those literals keep compiling and the exports stay
    // off the link line (emcc errors on missing exported symbols otherwise).
    const ctx: HookContext = .{
        .manifest_version = HOOK_ABI_VERSION,
        .backend_dep = undefined,
        .root_module = undefined,
        .root_artifact = undefined,
        .target = undefined,
        .optimize = .debug,
        .platform = .wasm,
        .ios_sdk_path = null,
        .android_target_sdk = null,
    };
    try testing.expect(!ctx.editor_preview);
    const opts: EmLinkOptions = .{
        .optimize = .debug,
        .lib_main = undefined,
        .lib_backend = undefined,
        .emsdk = undefined,
    };
    try testing.expect(!opts.editor_preview);
}

test "selectGreatestValidNdk: a stray dir doesn't shadow a valid older NDK" {
    const c1 = [_]NdkCandidate{
        .{ .name = "25.2.9519653", .has_sysroot = true },
        .{ .name = "26.1.10909125", .has_sysroot = true },
        .{ .name = "27.0.0", .has_sysroot = false },
    };
    try testing.expectEqualStrings("26.1.10909125", selectGreatestValidNdk(&c1).?);
    try testing.expectEqual(@as(?[]const u8, null), selectGreatestValidNdk(&.{}));
}

test "wasm link opt: default keeps the pre-#208 link args, in order" {
    const Case = struct { mode: std.lang.Optimize, want: []const []const u8 };
    const cases = [_]Case{
        .{ .mode = .debug, .want = &.{ "-Og", "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1" } },
        .{ .mode = .safe, .want = &.{ "-sASSERTIONS=1", "-O3" } },
        .{ .mode = .fast, .want = &.{ "-sASSERTIONS=0", "-O3" } },
        .{ .mode = .small, .want = &.{ "-sASSERTIONS=0", "-Oz" } },
    };
    for (cases) |c| {
        const got = emccOptimizeArgs(c.mode, .default);
        try std.testing.expectEqualDeep(c.want, got.slice());
    }
}

test "wasm link opt: an explicit level changes only -O" {
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-sASSERTIONS=1", "-O1" }), emccOptimizeArgs(.safe, .O1).slice());
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-sASSERTIONS=0", "-O3" }), emccOptimizeArgs(.small, .O3).slice());
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "-O1", "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1" }), emccOptimizeArgs(.debug, .O1).slice());
}

test "wasm link opt: parse LABELLE_WASM_LINK_OPT" {
    try std.testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt(null));
    try std.testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt(" "));
    try std.testing.expectEqual(WasmLinkOpt.O1, try parseWasmLinkOpt("O1"));
    try std.testing.expectError(error.InvalidWasmLinkOpt, parseWasmLinkOpt("-O1"));
    try std.testing.expectError(error.InvalidWasmLinkOpt, parseWasmLinkOpt("o1"));
}
