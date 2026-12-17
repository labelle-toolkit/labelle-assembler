//! emsdk activation preflight (labelle-assembler#492).
//!
//! The generated wasm `build.zig` links via the emsdk zig package's `emcc`, but
//! `b.dependency("emsdk", .{})` only fetches the emsdk *launcher* git repo — the
//! `emcc` under `upstream/emscripten/` does not exist until the toolchain is
//! downloaded with `./emsdk install latest && ./emsdk activate latest`. Without a
//! guard, a fresh `generate --platform wasm` + `zig build` fails with an opaque
//!
//!     error: ...upstream/emscripten/emcc file_hash FileNotFound
//!
//! which sent the last person on an hour-long debugging detour. This module emits
//! a small `ensureEmsdkActivated(b)` helper (plus its call site) into the
//! generated build.zig. The helper runs at configure time, BEFORE the emcc link
//! step, and — when the toolchain is missing — prints a clear, actionable message
//! naming the exact `cd <emsdk-pkg> && ./emsdk install latest && ./emsdk activate
//! latest` command, then exits. So the failure mode becomes a fix-it instruction
//! rather than a cache-hash riddle.
//!
//! Why an error (issue option (a)) and not system-emcc autodetection (option (b)):
//! the assembler does not own the emcc invocation — that lives in the backend's
//! `emLinkStep` / `post_wire` hook (a separate package). Redirecting it at a
//! system emcc + sysroot would require changing every backend hook, not the
//! generated build.zig. A clear error is the fix that is wholly the assembler's to
//! make, and it is enough to save the next person the debugging hour.
//!
//! EMSDK-aware (labelle-studio#25 / #535 Option A): the backend hooks now honour a
//! managed `EMSDK` env (cli#283 layout `<EMSDK>/upstream/emscripten/emcc`) — when
//! it is usable they link via that emcc instead of the zig-pkg dep. So the
//! preflight would WRONGLY fail if `EMSDK` selects a working managed toolchain
//! while the zig-pkg emsdk happens to be un-activated. The emitted helper therefore
//! short-circuits: if `EMSDK` names a usable toolchain (the #787 rule below), it
//! passes. Only
//! when there is no usable managed toolchain does it fall through to the zig-pkg
//! activation check + the #492 message — so the EMSDK-unset behaviour (and that
//! message) is unchanged. `managedToolchainReady` below is a pure mirror of the
//! decision, unit-testable without a real build. NOTE: this must ship together
//! with (or after) the backend hook change — an EMSDK-set + un-activated-zig-pkg
//! project would otherwise fail with the opaque FileNotFound the check exists to
//! prevent.
//!
//! Which `EMSDK` counts as usable (labelle-assembler#787): labelle-bgfx's rule
//! (`emsdk_source.resolve`, shared by labelle-imgui and labelle-audio). The
//! backends take emscripten from `EMSDK` only when it is installed
//! (`upstream/emscripten/emcc`, `emcc.bat` on a Windows host) AND activated
//! (`.emscripten`, the EM_CONFIG `emsdk activate` writes); otherwise they fall
//! back to the emsdk package. Accepting `emcc` alone reported a half-installed
//! emsdk as activated, so the build went on to the un-activated package and
//! hit the opaque FileNotFound anyway. The sysroot is NOT part of the rule:
//! since labelle-bgfx v0.38.1 (assembler#823) it may live under `EM_CACHE` or
//! still be cold, and the backend fills it at configure time.

const std = @import("std");

/// Pure predicate mirroring the managed-toolchain branch the emitted helper
/// runs at the consumer's configure time — factored out so the decision is
/// unit-testable without a real build, a real emsdk install, or the env.
///
/// Returns `true` (⇒ preflight passes, skip the zig-pkg activation check) iff
/// `EMSDK` is set, non-empty, and both `<EMSDK>/upstream/emscripten/<name>` (for
/// any `name` in `emcc_names`) and `<EMSDK>/.emscripten` exist per `probe` (#787, labelle-bgfx's rule; the
/// sysroot is not probed). Otherwise `false` ⇒ the caller falls through to the
/// zig-pkg check (which emits the #492 message when that too is un-activated).
/// A bogus/empty `EMSDK`, or one that is not installed or not activated, never
/// silently passes.
///
/// `emcc_names` are the host's wrappers (`emcc`; `emcc.bat` or `emcc.exe` on
/// Windows, where a newer emsdk may ship the `.exe`). `probe`
/// is injected so tests can supply a fake filesystem; the emitted helper uses
/// `std.Io.Dir.cwd().access` for the real probe.
pub fn managedToolchainReady(
    emsdk_env: ?[]const u8,
    emcc_names: []const []const u8,
    context: anytype,
    probe: *const fn (@TypeOf(context), []const u8) bool,
) bool {
    const root = emsdk_env orelse return false;
    if (root.len == 0) return false;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const has_emcc = for (emcc_names) |emcc_name| {
        const managed_emcc = std.mem.print(&buf, "{s}/upstream/emscripten/{s}", .{ root, emcc_name }) catch return false;
        if (probe(context, managed_emcc)) break true;
    } else false;
    if (!has_emcc) return false;
    const em_config = std.mem.print(&buf, "{s}/.emscripten", .{root}) catch return false;
    return probe(context, em_config);
}

/// Call site emitted inside the generated `build(b)` fn, just before the emcc
/// link step. Guards both the enum (`emccStep`/`emLinkStep`) and the manifest-v2
/// (`post_wire`) wasm paths — both resolve emcc through the same emsdk package.
pub const check_call = "    ensureEmsdkActivated(b);\n";

/// Top-level helper fn emitted into the generated build.zig. Leading blank line so
/// it separates cleanly from the preceding top-level decl.
pub const helper_fn =
    \\
    \\/// Preflight (labelle-assembler#492): fail early with an actionable message if
    \\/// the emsdk package's Emscripten toolchain has not been activated.
    \\///
    \\/// The emsdk package (`b.lazyDependency("emsdk", .{})`) is only the emsdk
    \\/// *launcher* repo; `emcc`
    \\/// under `upstream/emscripten/` does not exist until the toolchain is installed
    \\/// and activated. Without this check the wasm build fails with an opaque
    \\/// `...upstream/emscripten/emcc file_hash FileNotFound`.
    \\fn ensureEmsdkActivated(b: *std.Build) void {
    \\    const io = b.graph.io;
    \\    // Reads `EMSDK` and probes the filesystem while build.zig runs. Zig
    \\    // 0.17 caches the configure phase and neither is part of the cache
    \\    // key, so the result must not be cached.
    \\    b.graph.poisonCache();
    \\    // Managed toolchain (labelle cli#283): a valid `EMSDK` is used by the
    \\    // backend instead of the zig-pkg emsdk, so that one need not be
    \\    // activated. Valid is labelle-bgfx's rule (`emsdk_source.resolve`,
    \\    // labelle-assembler#787): installed (`upstream/emscripten/emcc`,
    \\    // `emcc.bat` on a Windows host) AND activated (`.emscripten`, the
    \\    // EM_CONFIG `emsdk activate` writes). The sysroot is not part of it: it
    \\    // may live under `EM_CACHE` or still be cold, and the backend fills it
    \\    // at configure time. Anything less falls through to the zig-pkg check,
    \\    // as the backend falls back to the package then.
    \\    // A Windows emsdk installs `emcc.bat` (and `.py`/`.ps1`), never an
    \\    // extensionless `emcc`; a newer one may ship `emcc.exe` instead. Both
    \\    // probes below accept any of the host's names.
    \\    const emcc_names: []const []const u8 = if (@import("builtin").os.tag == .windows) &.{ "emcc.bat", "emcc.exe" } else &.{"emcc"};
    \\    if (b.graph.environ_map.get("EMSDK")) |emsdk_root| {
    \\        if (emsdk_root.len != 0) {
    \\            const em_config = b.pathJoin(&.{ emsdk_root, ".emscripten" });
    \\            for (emcc_names) |emcc_name| {
    \\                const managed_emcc = b.pathJoin(&.{ emsdk_root, "upstream", "emscripten", emcc_name });
    \\                if (std.Io.Dir.cwd().access(io, managed_emcc, .{})) |_| {
    \\                    if (std.Io.Dir.cwd().access(io, em_config, .{})) |_| return else |_| {}
    \\                } else |_| {}
    \\            }
    \\        }
    \\    }
    \\    // `lazyDependency`, not `dependency`: the root zon may declare emsdk
    \\    // lazy (labelle-assembler#823), which `dependency` panics on. On the
    \\    // first configure it returns null and the build runner fetches the
    \\    // package and re-runs build(); an eager entry resolves at once.
    \\    const emsdk_dep = b.lazyDependency("emsdk", .{}) orelse return;
    \\    // The package root is a `Cache.Path` (a directory handle plus a sub
    \\    // path), not a string: probe through it so the answer does not
    \\    // depend on the directory `zig build` was started from.
    \\    const root = emsdk_dep.builder.root;
    \\    const activated = for (emcc_names) |emcc_name| {
    \\        if (root.access(io, b.pathJoin(&.{ "upstream", "emscripten", emcc_name }), .{})) |_| break true else |_| {}
    \\    } else false;
    \\    if (!activated) {
    \\        std.debug.print(
    \\            \\
    \\            \\[labelle] Emscripten (emsdk) is fetched but not activated — the wasm
    \\            \\build cannot find `emcc`. Download + activate the pinned toolchain once:
    \\            \\
    \\            \\    cd "{f}" && ./emsdk install latest && ./emsdk activate latest
    \\            \\
    \\            \\then re-run your `zig build` command. (labelle-assembler#492)
    \\            \\
    \\            \\
    \\        , .{root});
    \\        std.process.exit(1);
    \\    }
    \\}
    \\
;

/// Emit the guard call (inside the build fn, before the emcc link step).
pub fn emitCheckCall(w: anytype) !void {
    try w.writeAll(check_call);
}

/// Emit the top-level `ensureEmsdkActivated` helper fn.
pub fn emitHelperFn(w: anytype) !void {
    try w.writeAll(helper_fn);
}

// ── tests ──────────────────────────────────────────────────────────────────

test "check_call invokes the guard with the build object" {
    try std.testing.expectEqualStrings("    ensureEmsdkActivated(b);\n", check_call);
}

test "helper_fn names the exact activation command" {
    // The whole point of #492: the emitted message must name the actionable
    // `emsdk install latest && emsdk activate latest` command, keyed off the
    // resolved package root, so the reader can copy-paste the fix.
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "./emsdk install latest && ./emsdk activate latest") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "cd \"{f}\"") != null);
}

test "helper_fn checks the emcc path the opaque error complains about" {
    // The residual failure is `.../upstream/emscripten/emcc file_hash FileNotFound`;
    // the guard must probe exactly that path so it triggers on the same condition.
    // On a Windows host that file is `emcc.bat`: an activated Windows emsdk has
    // no extensionless `emcc`, and probing for one reported every activated
    // zig-pkg emsdk as not activated (labelle-bgfx#315).
    // A newer Windows emsdk may ship `emcc.exe` instead, so either is accepted.
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "const emcc_names: []const []const u8 = if (@import(\"builtin\").os.tag == .windows) &.{ \"emcc.bat\", \"emcc.exe\" } else &.{\"emcc\"};") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "const activated = for (emcc_names) |emcc_name| {") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "root.access(io, b.pathJoin(&.{ \"upstream\", \"emscripten\", emcc_name }), .{})) |_| break true") != null);
    // One probe name for both the managed EMSDK and the zig-pkg emsdk.
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "\"emscripten\", \"emcc\"") == null);
}

test "helper_fn defines the fn the call site invokes" {
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "fn ensureEmsdkActivated(b: *std.Build) void") != null);
    try std.testing.expect(std.mem.indexOf(u8, check_call, "ensureEmsdkActivated(b)") != null);
}

test "emitCheckCall / emitHelperFn write their constants" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try emitCheckCall(&aw.writer);
    try emitHelperFn(&aw.writer);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), check_call) != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "fn ensureEmsdkActivated") != null);
}

// ── EMSDK-aware branch (labelle-studio#25 / #535 Option A) ───────────────────

const ProbeCtx = struct {
    /// The paths this fake filesystem reports as existing.
    present: []const []const u8 = &.{},

    fn exists(self: ProbeCtx, path: []const u8) bool {
        for (self.present) |p| if (std.mem.eql(u8, p, path)) return true;
        return false;
    }
};

const valid_layout = [_][]const u8{
    "/opt/emsdk/upstream/emscripten/emcc",
    "/opt/emsdk/.emscripten",
};

test "managedToolchainReady: unset EMSDK never passes (⇒ zig-pkg check + #492)" {
    const ctx = ProbeCtx{ .present = &valid_layout };
    try std.testing.expect(!managedToolchainReady(null, &.{"emcc"}, ctx, ProbeCtx.exists));
}

test "managedToolchainReady: empty EMSDK never passes" {
    const ctx = ProbeCtx{ .present = &.{ "/upstream/emscripten/emcc", "/.emscripten" } };
    try std.testing.expect(!managedToolchainReady("", &.{"emcc"}, ctx, ProbeCtx.exists));
}

test "managedToolchainReady: installed + activated EMSDK passes, with no sysroot (#787)" {
    // labelle-bgfx's rule: emcc + .emscripten. No sysroot is present here (a
    // cold cache, or one under EM_CACHE): the backend fills it, so it must not
    // be required.
    const ctx = ProbeCtx{ .present = &valid_layout };
    try std.testing.expect(managedToolchainReady("/opt/emsdk", &.{"emcc"}, ctx, ProbeCtx.exists));
}

test "managedToolchainReady: EMSDK set but managed emcc missing ⇒ falls through" {
    // A bogus EMSDK (no emcc under it) must NOT silently pass — the caller then
    // runs the zig-pkg activation check rather than assuming a managed toolchain.
    const ctx = ProbeCtx{ .present = &.{"/opt/emsdk/.emscripten"} };
    try std.testing.expect(!managedToolchainReady("/opt/emsdk", &.{"emcc"}, ctx, ProbeCtx.exists));
}

test "managedToolchainReady: installed but not activated (no .emscripten) ⇒ falls through (#787)" {
    // The backend falls back to the package for this EMSDK, so the preflight
    // must not report it as activated.
    const ctx = ProbeCtx{ .present = &.{"/opt/emsdk/upstream/emscripten/emcc"} };
    try std.testing.expect(!managedToolchainReady("/opt/emsdk", &.{"emcc"}, ctx, ProbeCtx.exists));
}

test "managedToolchainReady: probes the host's emcc wrappers (emcc.bat or emcc.exe on Windows)" {
    const windows_names: []const []const u8 = &.{ "emcc.bat", "emcc.exe" };
    const bat = ProbeCtx{ .present = &.{ "C:/emsdk/upstream/emscripten/emcc.bat", "C:/emsdk/.emscripten" } };
    try std.testing.expect(managedToolchainReady("C:/emsdk", windows_names, bat, ProbeCtx.exists));
    try std.testing.expect(!managedToolchainReady("C:/emsdk", &.{"emcc"}, bat, ProbeCtx.exists));
    const exe = ProbeCtx{ .present = &.{ "C:/emsdk/upstream/emscripten/emcc.exe", "C:/emsdk/.emscripten" } };
    try std.testing.expect(managedToolchainReady("C:/emsdk", windows_names, exe, ProbeCtx.exists));
    // A wrapper without `.emscripten` is still not activated.
    const no_config = ProbeCtx{ .present = &.{"C:/emsdk/upstream/emscripten/emcc.exe"} };
    try std.testing.expect(!managedToolchainReady("C:/emsdk", windows_names, no_config, ProbeCtx.exists));
}

test "emitted helper applies the bgfx EMSDK rule: emcc (host wrapper) + .emscripten, no sysroot (#787)" {
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "if (@import(\"builtin\").os.tag == .windows) &.{ \"emcc.bat\", \"emcc.exe\" } else &.{\"emcc\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "for (emcc_names) |emcc_name| {") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "b.pathJoin(&.{ emsdk_root, \"upstream\", \"emscripten\", emcc_name })") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "b.pathJoin(&.{ emsdk_root, \".emscripten\" })") != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "std.Io.Dir.cwd().access(io, em_config, .{})) |_| return") != null);
    // Neither the sysroot nor EM_CACHE gates the managed branch.
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "sysroot/include") == null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "\"sysroot\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "environ_map.get(\"EM_CACHE\")") == null);
}

test "emitted helper honours a managed EMSDK before the zig-pkg check" {
    // The EMSDK branch must appear, look up `EMSDK` from the build graph env, probe
    // the managed `upstream/emscripten/emcc`, and short-circuit — all BEFORE the
    // zig-pkg `b.lazyDependency("emsdk", .{})` resolution.
    const emsdk_branch = "b.graph.environ_map.get(\"EMSDK\")";
    const managed_probe = "std.Io.Dir.cwd().access(io, managed_emcc, .{})";
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, emsdk_branch) != null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, managed_probe) != null);
    const branch_idx = std.mem.indexOf(u8, helper_fn, emsdk_branch).?;
    const zigpkg_idx = std.mem.indexOf(u8, helper_fn, "const emsdk_dep = b.lazyDependency(\"emsdk\", .{}) orelse return").?;
    try std.testing.expect(branch_idx < zigpkg_idx);
}

test "emitted helper never calls b.dependency on emsdk (lazy-safe, #823)" {
    // A root zon may declare emsdk `.lazy = true` (a manifest's
    // `RootBuildDep.lazy`); `b.dependency` panics on a lazy entry, while
    // `lazyDependency` works for both lazy and eager declarations.
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "b.dependency(\"emsdk\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, "b.lazyDependency(\"emsdk\", .{}) orelse return") != null);
}

test "emitted #492 message is byte-identical (EMSDK-unset path unchanged)" {
    // The whole point of #492 must survive the EMSDK-aware refactor untouched:
    // the exact actionable message block, verbatim.
    const msg =
        "        std.debug.print(\n" ++
        "            \\\\\n" ++
        "            \\\\[labelle] Emscripten (emsdk) is fetched but not activated — the wasm\n" ++
        "            \\\\build cannot find `emcc`. Download + activate the pinned toolchain once:\n" ++
        "            \\\\\n" ++
        "            \\\\    cd \"{f}\" && ./emsdk install latest && ./emsdk activate latest\n" ++
        "            \\\\\n" ++
        "            \\\\then re-run your `zig build` command. (labelle-assembler#492)\n" ++
        "            \\\\\n" ++
        "            \\\\\n" ++
        "        , .{root});\n" ++
        "        std.process.exit(1);";
    try std.testing.expect(std.mem.indexOf(u8, helper_fn, msg) != null);
}

test "emitted helper fn parses as valid Zig" {
    // Wrap the helper in a minimal std-importing unit so `std.zig.Ast.parse`
    // sees a complete file — guards against a typo in the emitted source.
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try aw.writer.writeAll("const std = @import(\"std\");\n");
    try emitHelperFn(&aw.writer);
    const src = try std.testing.allocator.dupeSentinel(u8, aw.written(), 0);
    defer std.testing.allocator.free(src);
    var ast = try std.zig.Ast.parse(std.testing.allocator, src, .{});
    defer ast.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), ast.errors.len);
}
