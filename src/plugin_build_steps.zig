//! Plugin build-integration hooks (labelle-assembler#586) — the declarative
//! `.build` block of `plugin.labelle`.
//!
//! A plugin that must run an EXTERNAL build producing a linkable artifact
//! (`cargo build` for a Rust module, `go build -buildmode=c-archive`, …)
//! declares
//! the commands and the produced artifact in its manifest:
//!
//! ```zon
//! .build = .{
//!     .steps = .{
//!         .{ .name = "cargo-lib",
//!            .command = .{ "cargo", "build", "--release", "--target-dir", "{cache}" },
//!            .cwd = "native",                        // package-relative
//!            .artifact = "{cache}/release/libfoo.a", // produced staticlib/object
//!            .link = .static_lib },                  // how the game consumes it
//!     },
//! },
//! ```
//!
//! ── When steps run: generated-BUILD-time, not generate-time ─────────────
//! Steps are emitted into the generated `build.zig` as
//! `b.addSystemCommand(...)` run steps, artifact wired via
//! `addObjectFile` + step dependencies (`build_files/build_zig.zig`,
//! `emitPluginBuildSteps`). They execute on every `zig build`, NOT during
//! `labelle generate`, because:
//!
//!   1. rebuilds ride zig's build graph — edit the plugin's native sources
//!      and the next `zig build` re-runs the (internally incremental)
//!      tool; a generate-time exec would go stale until the next generate;
//!   2. the concrete cross-compilation triple only EXISTS at build time on
//!      android (the v2 backend `resolve_target` hook runs inside
//!      build.zig), so a `{target}`-parameterised command cannot be
//!      resolved at generate time;
//!   3. `labelle generate && zig build` (the acceptance shape) behaves
//!      identically either way for the first build.
//!
//! There is no generate-time HOST-tool flavor: nothing a step produces
//! feeds codegen. A plugin that needs one would add a `.stage = .generate`
//! variant of this schema.
//!
//! ── Placeholders (the WHOLE templating language) ────────────────────────
//! Exactly four placeholder forms may appear inside `command` args and
//! `artifact`; there is no other substitution — no shell, no `$VAR` /
//! environment expansion, no globbing:
//!
//!   `{package}` — absolute path of the plugin's STAGED package copy
//!                 (`<output>/deps/labelle-<name>`, the same bytes the game
//!                 links; cache-resolved dir when deps staging fell back).
//!                 Substituted at generate time.
//!   `{cache}`   — a per-plugin, per-target persistent work dir
//!                 (`<build-root>/plugin-build/<name>`). OUTSIDE the wiped
//!                 deps tree, so tool caches (cargo's target dir…) survive
//!                 re-generates; per backend×platform build root, so
//!                 cross-target artifacts never collide. Substituted at
//!                 build time (`b.pathFromRoot`).
//!   `{target}`  — the resolved zig target triple (e.g.
//!                 `aarch64-linux-android`), substituted at build time via
//!                 `target.result.zigTriple`. Command authors owe any
//!                 tool-specific triple mapping (a cargo target name is not
//!                 a zig triple) to their own command.
//!   `{staticlib:NAME}` — the target OS's static-library FILENAME for
//!                 `NAME` ([A-Za-z0-9_-], ≤ 64): `libNAME.a` everywhere
//!                 except Windows, where toolchains (cargo, MSVC-style
//!                 linkers) emit `NAME.lib`. Substituted at build time via
//!                 `target.result.os.tag`, so one declared artifact path
//!                 finds the produced file on every desktop OS — a
//!                 `desktop`-allowlisted cargo step with a hardcoded
//!                 `libfoo.a` would build fine on Windows and then fail to
//!                 link. Valid in `command` args and in the `artifact` TAIL
//!                 (never in the root, never in `cwd`).
//!
//! Any other `{...}` token — and any stray `{`/`}` — is rejected at
//! generate time (`error.PluginBuildUnknownPlaceholder`), so a typo'd
//! placeholder can never silently reach the emitted argv.
//!
//! ── Per-OS system libraries (`.system_libs`) ────────────────────────────
//! A linked artifact may need SYSTEM libraries resolved at the game's
//! final link — the canonical case is a rust `panic = "unwind"` staticlib,
//! whose Linux link set is `gcc_s util rt pthread m dl` (`--print
//! native-static-libs`), while macOS needs none of them (libSystem) and
//! linking `gcc_s` there would fail. The need is per target OS, so the
//! schema is per-OS lists (the `manifest_v2.OsLibs` vocabulary: `.linux`,
//! `.macos`, `.windows` — desktop v1):
//!
//! ```zon
//! .system_libs = .{ .linux = .{ "gcc_s", "util", "rt", "pthread", "m", "dl" } },
//! ```
//!
//! Emitted into the generated build.zig as a build-time
//! `switch (target.result.os.tag)` of `linkSystemLibrary` calls on the
//! game artifact's root module (the same shape backend manifests emit), so
//! ONE generated build.zig carries every OS's arm and the resolved target
//! picks. Requires `.link != .none` — system libs accompany a consumed
//! artifact, they are not a standalone mechanism.
//!
//! ── Determinism & safety posture ────────────────────────────────────────
//! Commands are DECLARED argv arrays in a manifest you can read: no shell
//! interpretation, no env expansion, cwd is validated to stay inside the
//! staged package, and the artifact must land under `{cache}/` or
//! `{package}/`. That posture is AUDITABILITY, not sandboxing: a hostile
//! plugin can still run arbitrary code AT BUILD TIME — exactly like any
//! build dependency (a `build.zig`, a `plugin.hook.zig` (#518), a cargo
//! build script) can. What the declarative form buys is that the entire
//! exec surface is visible in `plugin.labelle` before you build, instead
//! of buried in imperative build code. Steps run with the invoking user's
//! environment (build tools legitimately need HOME/PATH); argv itself is
//! never env-expanded.
//!
//! ── Platform constraints ────────────────────────────────────────────────
//! A step may declare `.platforms = .{ "desktop", "android" }` (labelle
//! platform names, the `config.Platform` vocabulary). Generating a project
//! whose platform is NOT in a declared allowlist FAILS with a pointed
//! error naming the plugin, step, platform, and allowlist — a plugin that
//! cannot produce (say) a wasm artifact must fail the wasm generate up
//! front rather than let the game die at link time with missing symbols.
//! Absent/empty allowlist = every platform (the command runs on the HOST;
//! cross-target correctness is the command's job, aided by `{target}`).
//!
//! ── Schema strictness & manifest compatibility ──────────────────────────
//! The manifest-level parse keeps its documented forward-compat
//! (`ignore_unknown_fields = true`, see `plugin_manifest/plugin.zig`), so
//! OLD assemblers ignore a `.build` block entirely (the plugin then fails
//! at the game's link step with missing symbols — plugin authors that hard
//! -require build steps should document the minimum assembler). Like every
//! additive optional key before it (`.resources`, `.packs`), `.build` does
//! NOT bump `manifest_version`.
//! WITHIN the `.build` subtree, though, unknown keys hard-fail: this
//! module re-parses just the `.build` node strictly
//! (`ignore_unknown_fields = false` via `fromZoirNodeAlloc`), because a
//! typo'd `.artifcat` that silently parses would produce a command whose
//! output is never linked — the worst kind of silent no-op.

const std = @import("std");
const zon_owned = @import("zon_owned.zig");
const config = @import("config.zig");
const removed_targets = @import("removed_targets.zig");
const cache = @import("cache.zig");

/// Directory (under the generated build root) that holds every plugin's
/// persistent `{cache}` work dir: `<build-root>/plugin-build/<plugin>/`.
/// Deliberately OUTSIDE `deps/` (wiped and re-hardlinked each generate) so
/// tool caches survive.
pub const CACHE_DIR_NAME = "plugin-build";

pub const PLACEHOLDER_CACHE = "{cache}";
pub const PLACEHOLDER_PACKAGE = "{package}";
pub const PLACEHOLDER_TARGET = "{target}";
/// The crystal `--target` triple for the resolved zig target
/// (labelle-engine#741): `<arch>-apple-darwin` / `<arch>-linux-gnu`,
/// arch ∈ {aarch64, x86_64}.
/// Substituted at build time (a shared const in the generated build.zig
/// that @panics with a pointed message on an unsupported cross-configure;
/// the generate-time `.os` + platform gates keep supported projects from
/// reaching it).
pub const PLACEHOLDER_CRYSTAL_TARGET = "{crystal_target}";
/// Prefix of the parameterized `{staticlib:NAME}` form (module doc): the
/// target OS's static-library filename for NAME, resolved at build time.
pub const PLACEHOLDER_STATICLIB_PREFIX = "{staticlib:";
/// Prefix of the parameterized `{crystal_env:VAR}` form — legal ONLY as a
/// whole `.library_paths` entry (never in argv/artifact/cwd): resolved AT
/// GENERATE by running `crystal env VAR` and splitting the output on `:`
/// (one path per entry, empties skipped, whitespace trimmed.
/// `CRYSTAL_LIBRARY_PATH` is a colon-separated LIST; a whole-value
/// addLibraryPath would turn any multi-entry environment into one bogus
/// literal path and lose gc/pcre2 at the final link).
pub const PLACEHOLDER_CRYSTAL_ENV_PREFIX = "{crystal_env:";

/// How the generated build consumes a step's produced artifact.
/// `static_lib` and `object` both wire through `addObjectFile` (zig's
/// build API treats `.a`/`.o` inputs uniformly there); the distinction is
/// declarative intent and headroom for modes that will NOT be uniform
/// (shared libs need rpath handling — not in v1). `none` = a pure command
/// step (e.g. a codegen pass a later step consumes); it links nothing.
pub const LinkMode = enum { none, object, static_lib };

/// Per-OS system libraries a step's linked artifact needs at the game's
/// final link (module doc: the rust `panic = "unwind"` staticlib case).
/// Same OS vocabulary as `manifest_v2.OsLibs` — desktop v1.
pub const SystemLibs = struct {
    linux: []const []const u8 = &.{},
    macos: []const []const u8 = &.{},
    windows: []const []const u8 = &.{},

    pub fn isEmpty(self: SystemLibs) bool {
        return self.linux.len == 0 and self.macos.len == 0 and self.windows.len == 0;
    }
};

/// One declared build step. Field vocabulary is CLOSED — the strict
/// subtree parse rejects unknown keys (see module doc).
pub const Step = struct {
    /// Diagnostic name ([A-Za-z0-9_-], ≤ 64 chars). Appears in generate
    /// errors and emitted build.zig comments; generated variable names use
    /// the step INDEX, so this never has to be a Zig identifier.
    name: []const u8,
    /// The declared argv. `command[0]` is the program — PATH-resolved by
    /// the OS or an absolute path; the assembler never shells out.
    command: []const []const u8,
    /// Package-relative working directory (plain relative path, no
    /// placeholders, no `..`). Absent = the package root. The command
    /// always runs INSIDE the staged package (posture, module doc).
    cwd: ?[]const u8 = null,
    /// Produced artifact path, rooted at `{cache}/` or `{package}/`.
    /// Required when `link != .none`, forbidden when `link == .none`.
    artifact: ?[]const u8 = null,
    link: LinkMode = .none,
    /// Per-OS system libraries the CONSUMING artifact links when this
    /// step's artifact is linked (module doc). Requires `link != .none`.
    system_libs: SystemLibs = .{},
    /// Library SEARCH paths the game's final link needs when this step's
    /// artifact is linked (crystal's runtime libs live wherever the
    /// toolchain keeps them). Each entry is EITHER a literal path or the
    /// whole-entry `{crystal_env:VAR}` token, resolved at generate time
    /// (module doc). Requires `link != .none`, like `system_libs`.
    library_paths: []const []const u8 = &.{},
    /// Target-OS allowlist (`macos`/`linux`/`windows` — the `SystemLibs`
    /// vocabulary). Empty = all OSes. Steps whose allowlist excludes the
    /// generate's target OS are NOT emitted (the crystal main-localization
    /// pass differs per OS: `ld -r` on macOS, `objcopy` on linux — one
    /// step each, exactly one selected). Orthogonal to `.platforms`
    /// (labelle platform: desktop/android/…): `.os` narrows WITHIN
    /// desktop.
    os: []const []const u8 = &.{},
    /// Platform allowlist (labelle platform names). Empty = all.
    platforms: []const []const u8 = &.{},
};

/// Parsed `.build` block of one plugin. Owns every slice reachable from
/// `steps` (deep copies made by the ZON parser); release with `deinit`.
pub const BuildSteps = struct {
    steps: []const Step,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *BuildSteps) void {
        zon_owned.free(self.allocator, self.steps);
        self.steps = &.{};
    }
};

// The strict-parse target: `.build` may (v1: does) carry only `.steps`.
const ZonBuildBlock = struct {
    steps: []const Step = &.{},
};

// ── Errors ─────────────────────────────────────────────────────────────
//
//   error.PluginBuildParseError          — `.build` subtree rejected (unknown key,
//                                          wrong shape, bad enum, …)
//   error.PluginBuildBadStepName         — step name empty/oversized/unsafe
//   error.PluginBuildEmptyCommand        — a step declared no argv
//   error.PluginBuildUnknownPlaceholder  — `{typo}` or stray brace in an arg
//                                          or artifact
//   error.PluginBuildUnsafePath          — cwd/artifact escapes (absolute,
//                                          `..`, `\`, drive colon, …)
//   error.PluginBuildMissingArtifact     — link != .none without artifact
//   error.PluginBuildArtifactWithoutLink — artifact with link == .none
//   error.PluginBuildBadArtifactRoot     — artifact not rooted at {cache}/
//                                          or {package}/
//   error.PluginBuildUnknownPlatform     — `.platforms` entry outside the
//                                          config.Platform vocabulary
//   error.PluginBuildBadSystemLibName    — a `.system_libs` name outside
//                                          [A-Za-z0-9_.+-] (≤ 64)
//   error.PluginBuildSystemLibsWithoutLink — `.system_libs` on a step with
//                                          link == .none (nothing is linked,
//                                          so nothing needs system libs)
//   error.PluginBuildUnknownOs           — an `.os` entry outside the
//                                          macos/linux/windows vocabulary
//   error.PluginBuildBadLibraryPath      — a `.library_paths` entry that is
//                                          neither a plain path nor a whole
//                                          `{crystal_env:VAR}` token
//   error.PluginBuildLibraryPathsWithoutLink — `.library_paths` on a step
//                                          with link == .none
//
// Raised by root.zig's generate-time wiring (not this loader):
//
//   error.PluginBuildUnsupportedPlatform — project platform not in a step's
//                                          allowlist (`stepAllowsPlatform`)
//   error.PluginBuildMissingCwd          — a declared cwd does not exist in
//                                          the staged package
//   error.CrystalEnvUnavailable          — a `{crystal_env:VAR}` entry
//                                          needs `crystal env`, which is
//                                          not runnable on this host

fn diag(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("labelle: " ++ fmt ++ "\n", args);
}

// ── Placeholder scanning ───────────────────────────────────────────────

/// The placeholder starting at `text[i]`, or null — the three exact
/// tokens plus the parameterized `{staticlib:NAME}` form (whose returned
/// slice is the WHOLE token, NAME included). This IS the whole templating
/// language; a malformed staticlib token (empty/unsafe NAME, no closing
/// brace) is NOT a placeholder and fails `validatePlaceholders`.
pub fn placeholderAt(text: []const u8, i: usize) ?[]const u8 {
    const candidates = [_][]const u8{ PLACEHOLDER_CACHE, PLACEHOLDER_PACKAGE, PLACEHOLDER_TARGET, PLACEHOLDER_CRYSTAL_TARGET };
    for (candidates) |ph| {
        if (std.mem.startsWith(u8, text[i..], ph)) return ph;
    }
    if (std.mem.startsWith(u8, text[i..], PLACEHOLDER_STATICLIB_PREFIX)) {
        const name_start = i + PLACEHOLDER_STATICLIB_PREFIX.len;
        const close = std.mem.indexOfScalarPos(u8, text, name_start, '}') orelse return null;
        const name = text[name_start..close];
        // NAME shares the step-name charset ([A-Za-z0-9_-], ≤ 64): it
        // becomes a filename component, so path separators, dots and
        // format-string metacharacters must never pass.
        if (!isSafeStepName(name)) return null;
        return text[i .. close + 1];
    }
    return null;
}

/// True when `ph` (a `placeholderAt` result) is a `{staticlib:NAME}` token.
pub fn isStaticlibPlaceholder(ph: []const u8) bool {
    return std.mem.startsWith(u8, ph, PLACEHOLDER_STATICLIB_PREFIX);
}

/// The NAME of a `{staticlib:NAME}` token (`ph` must satisfy
/// `isStaticlibPlaceholder`).
pub fn staticlibName(ph: []const u8) []const u8 {
    return ph[PLACEHOLDER_STATICLIB_PREFIX.len .. ph.len - 1];
}

/// True when `text` contains a (well-formed) `{staticlib:NAME}` token.
/// The `containsPlaceholder` analog for the parameterized form — exact
/// substring search can't know where NAME ends, so this walks the
/// placeholder scanner instead.
pub fn containsStaticlibPlaceholder(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, i, '{')) |p| {
        if (placeholderAt(text, p)) |ph| {
            if (isStaticlibPlaceholder(ph)) return true;
            i = p + ph.len;
        } else {
            i = p + 1;
        }
    }
    return false;
}

// ── {crystal_env:VAR} (.library_paths entries) ─────────────────────────

/// True when `entry` is EXACTLY one well-formed `{crystal_env:VAR}` token
/// (VAR: [A-Z0-9_], 1..64). The token is whole-entry only — it expands to
/// a LIST of paths, so embedding it mid-path is meaningless.
pub fn isCrystalEnvToken(entry: []const u8) bool {
    if (!std.mem.startsWith(u8, entry, PLACEHOLDER_CRYSTAL_ENV_PREFIX)) return false;
    if (entry.len < PLACEHOLDER_CRYSTAL_ENV_PREFIX.len + 2) return false;
    if (entry[entry.len - 1] != '}') return false;
    const name = entry[PLACEHOLDER_CRYSTAL_ENV_PREFIX.len .. entry.len - 1];
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        if (!ok) return false;
    }
    return true;
}

/// The VAR of a `{crystal_env:VAR}` entry (`isCrystalEnvToken` must hold).
pub fn crystalEnvVar(entry: []const u8) []const u8 {
    return entry[PLACEHOLDER_CRYSTAL_ENV_PREFIX.len .. entry.len - 1];
}

/// Append the entries of a colon-separated crystal path value to `out`
/// (owned dupes): one path per entry, empties skipped, whitespace (the
/// trailing newline of `crystal env` output) trimmed.
pub fn appendCrystalPathEntries(
    allocator: std.mem.Allocator,
    value: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    var it = std.mem.tokenizeScalar(u8, value, ':');
    while (it.next()) |raw| {
        const entry = std.mem.trim(u8, raw, " \t\r\n");
        if (entry.len == 0) continue;
        const owned = try allocator.dupe(u8, entry);
        errdefer allocator.free(owned);
        try out.append(allocator, owned);
    }
}

/// TEST SEAM: when set, `resolveCrystalEnv` splits THIS value instead of
/// running `crystal env` — the suite must not depend on a crystal
/// toolchain (the same override-instead-of-exec pattern as the declare
/// phase's runner seam). Production never sets it.
pub threadlocal var crystal_env_output_override: ?[]const u8 = null;

/// Resolve one `{crystal_env:VAR}` token: run `crystal env VAR` and append
/// the split entries (`appendCrystalPathEntries`) to `out`. A host without
/// a runnable `crystal` fails pointedly — the step that declared the token
/// cannot produce a linkable game without the toolchain's library dirs.
pub fn resolveCrystalEnv(
    allocator: std.mem.Allocator,
    plugin_name: []const u8,
    step_name: []const u8,
    var_name: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    if (crystal_env_output_override) |v| {
        return appendCrystalPathEntries(allocator, v, out);
    }

    const io = config.globalIo();
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "crystal", "env", var_name },
    }) catch |err| {
        diag(
            "plugin '{s}' step '{s}' needs `crystal env {s}` ({{crystal_env:{s}}} in .library_paths), " ++
                "but `crystal` could not be run: {s}\n" ++
                "  install the crystal toolchain (https://crystal-lang.org/install/) or drop the step",
            .{ plugin_name, step_name, var_name, var_name, @errorName(err) },
        );
        return error.CrystalEnvUnavailable;
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code != 0) {
            diag(
                "plugin '{s}' step '{s}': `crystal env {s}` exited {d}\n{s}",
                .{ plugin_name, step_name, var_name, code, result.stderr },
            );
            return error.CrystalEnvUnavailable;
        },
        else => {
            diag(
                "plugin '{s}' step '{s}': `crystal env {s}` terminated abnormally",
                .{ plugin_name, step_name, var_name },
            );
            return error.CrystalEnvUnavailable;
        },
    }
    try appendCrystalPathEntries(allocator, result.stdout, out);
}

/// Reject any `{`/`}` that is not part of a recognized placeholder. Keeps
/// the templating language closed: a typo'd `{cachce}` fails generate
/// instead of reaching the emitted argv as literal text.
pub fn validatePlaceholders(text: []const u8) error{PluginBuildUnknownPlaceholder}!void {
    var i: usize = 0;
    while (i < text.len) {
        switch (text[i]) {
            '{' => {
                const ph = placeholderAt(text, i) orelse return error.PluginBuildUnknownPlaceholder;
                i += ph.len;
            },
            '}' => return error.PluginBuildUnknownPlaceholder,
            else => i += 1,
        }
    }
}

/// True when `text` contains `ph` (one of the PLACEHOLDER_* tokens).
pub fn containsPlaceholder(text: []const u8, ph: []const u8) bool {
    return std.mem.indexOf(u8, text, ph) != null;
}

// ── Path safety ────────────────────────────────────────────────────────

/// A plain relative path that cannot escape its root: non-empty, no
/// leading `/`, no `\` (declare with `/`; windows join handles it), no
/// `:` (drive letters / URL schemes), no NUL, and no `.`/`..`/empty
/// segments. Multi-segment (`native/gen`) is fine — unlike
/// `plugin_manifest.isSafeDirName`, which guards single convention-dir
/// SEGMENTS, these are paths.
pub fn isSafeRelPath(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/') return false;
    if (std.mem.indexOfAny(u8, p, "\\:") != null) return false;
    if (std.mem.indexOfScalar(u8, p, 0) != null) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return false;
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

fn isSafeStepName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

/// A system-library name safe to splice into `linkSystemLibrary("…")`:
/// the step-name charset plus `.` and `+` (`stdc++`, versioned SONAMEs).
/// No path separators, no braces — never a placeholder host.
fn isSafeSystemLibName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-' or c == '.' or c == '+';
        if (!ok) return false;
    }
    return true;
}

/// `isSafeRelPath` for the ARTIFACT tail, where a `{staticlib:NAME}` token
/// is legal as ordinary filename content (module doc). Every other rule is
/// byte-identical to `isSafeRelPath` + the no-brace check the tail had
/// before the token existed: `{cache}`/`{package}`/`{target}` in the tail
/// stay rejected (a mid-path root would double-substitute), as do stray
/// braces, `..`/`.`/empty segments, `\`, bare `:` and NUL (the `:` inside
/// a well-formed token is consumed by the token skip).
pub fn isSafeArtifactTail(p: []const u8) bool {
    if (p.len == 0) return false;
    if (p[0] == '/') return false;
    var i: usize = 0;
    var seg_len: usize = 0;
    var seg_dots_only = true;
    while (i < p.len) {
        const ch = p[i];
        switch (ch) {
            '{' => {
                const ph = placeholderAt(p, i) orelse return false;
                if (!isStaticlibPlaceholder(ph)) return false;
                i += ph.len;
                seg_len += 1;
                seg_dots_only = false;
                continue;
            },
            '}', '\\', ':', 0 => return false,
            '/' => {
                if (seg_len == 0 or seg_dots_only) return false;
                seg_len = 0;
                seg_dots_only = true;
            },
            else => {
                if (ch != '.') seg_dots_only = false;
                seg_len += 1;
            },
        }
        i += 1;
    }
    return seg_len > 0 and !seg_dots_only;
}

// ── Platform gate ──────────────────────────────────────────────────────

/// Generate-time check: may `step` run for `platform`? Empty allowlist =
/// yes. root.zig raises `error.PluginBuildUnsupportedPlatform` (with a
/// pointed diagnostic) when this returns false — a constrained plugin must
/// fail the generate up front, not the game's link step later.
pub fn stepAllowsPlatform(step: Step, platform: config.Platform) bool {
    if (step.platforms.len == 0) return true;
    for (step.platforms) |p| {
        if (std.mem.eql(u8, p, @tagName(platform))) return true;
    }
    return false;
}

/// Generate-time check: is `step` emitted for the target OS? Empty `.os`
/// allowlist = every OS. Unlike the platform gate (which REJECTS the
/// generate), an OS miss merely FILTERS the step out — the crystal entry
/// declares one localization step per OS and exactly one is selected;
/// root.zig then gates the FILTERED result (no steps / no artifact for
/// the OS = pointed errors).
pub fn stepAllowsOs(step: Step, os_tag: std.Target.Os.Tag) bool {
    if (step.os.len == 0) return true;
    for (step.os) |o| {
        if (std.mem.eql(u8, o, @tagName(os_tag))) return true;
    }
    return false;
}

// ── Loading ────────────────────────────────────────────────────────────

/// Read and strictly parse the `.build` block of `<plugin_dir>/plugin.labelle`.
///
/// Returns null when the plugin has no manifest OR the manifest has no
/// `.build` key (the common case — every plugin before #586). The
/// MANIFEST-level schema (name, manifest_version, convention_dirs, …) is
/// validated by `plugin_manifest.loadFromDir` on its own pass; this loader
/// deliberately reads the file independently so the two additive schema
/// surfaces (#586 `.build`, #591 `.params`) never edit shared parsing code.
///
/// The subtree parse runs with `ignore_unknown_fields = false` (module
/// doc: a typo'd step key must hard-fail), then every step is validated:
/// name/argv/placeholder/path/link/platform rules — see the error table.
pub fn loadFromDir(
    allocator: std.mem.Allocator,
    plugin_dir: []const u8,
    plugin_name: []const u8,
) !?BuildSteps {
    const manifest_path = try std.fs.path.join(allocator, &.{ plugin_dir, "plugin.labelle" });
    defer allocator.free(manifest_path);

    const cwd = std.Io.Dir.cwd();
    const raw_bytes = cwd.readFileAlloc(config.globalIo(), manifest_path, allocator, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer allocator.free(raw_bytes);

    const raw_z = try allocator.dupeSentinel(u8, raw_bytes, 0);
    defer allocator.free(raw_z);

    return loadFromSource(allocator, raw_z, plugin_name, manifest_path);
}

/// The shared parse front half of both manifest-subtree loaders: source →
/// Ast → Zoir with the loader's diagnostics. Caller owns both (deinit in
/// reverse order).
const ParsedZon = struct {
    ast: std.zig.Ast,
    zoir: std.zig.Zoir,

    fn deinit(self: *ParsedZon, allocator: std.mem.Allocator) void {
        self.zoir.deinit(allocator);
        self.ast.deinit(allocator);
    }
};

fn parseManifestZon(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    plugin_name: []const u8,
    manifest_path: []const u8,
) !ParsedZon {
    var ast = try std.zig.Ast.parse(allocator, source, .{ .mode = .zon });
    errdefer ast.deinit(allocator);
    if (ast.errors.len != 0) {
        // A syntactically broken manifest is `plugin_manifest.loadFromDir`'s
        // error domain (it parses the same file and names the problem);
        // report the same class of error here for standalone robustness.
        diag(
            "failed to parse plugin.labelle for plugin '{s}' at {s} (syntax error)",
            .{ plugin_name, manifest_path },
        );
        return error.PluginBuildParseError;
    }

    var zoir = try std.zig.ZonGen.generate(allocator, ast, .{ .parse_str_lits = false });
    errdefer zoir.deinit(allocator);
    if (zoir.hasCompileErrors()) {
        diag(
            "failed to parse plugin.labelle for plugin '{s}' at {s} (invalid ZON)",
            .{ plugin_name, manifest_path },
        );
        return error.PluginBuildParseError;
    }
    return .{ .ast = ast, .zoir = zoir };
}

/// The root struct's `name` field node, or null (absent key / non-struct
/// root — both "no such block").
fn rootStructField(zoir: std.zig.Zoir, name: []const u8) ?std.zig.Zoir.Node.Index {
    return switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |sl| {
            for (sl.names, 0..) |n, i| {
                if (std.mem.eql(u8, n.get(&zoir), name)) return sl.vals.at(@intCast(i));
            }
            return null;
        },
        else => null,
    };
}

/// Strict subtree parse of the `.build` block: unknown
/// keys ANYWHERE under the node hard-fail. A Diagnostics is REQUIRED for
/// leak-freedom, not just messaging: the parser allocates the type-check
/// failure message unconditionally, and only a Diagnostics ever owns it.
fn parseStrictSubtree(
    comptime T: type,
    allocator: std.mem.Allocator,
    parsed_zon: ParsedZon,
    node: std.zig.Zoir.Node.Index,
    plugin_name: []const u8,
    manifest_path: []const u8,
    comptime block_label: []const u8,
    comptime allowed_hint: []const u8,
) !T {
    var pdiag: zon_owned.Diagnostics = .{};
    return zon_owned.fromZoirNodeAlloc(
        T,
        allocator,
        parsed_zon.ast,
        parsed_zon.zoir,
        node,
        &pdiag,
        .{ .ignore_unknown_fields = false },
    ) catch |err| switch (err) {
        error.ParseZon => {
            diag(
                "plugin '{s}' has an invalid " ++ block_label ++ " block at {s}\n  {f}\n" ++
                    "  allowed: " ++ allowed_hint ++ "\n" ++
                    "  unknown keys are rejected (typos must not silently drop a step's wiring)",
                .{ plugin_name, manifest_path, &pdiag },
            );
            pdiag.deinit(allocator);
            return error.PluginBuildParseError;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    // On success `pdiag` owns nothing — no deinit.
}

/// Per-step validation of a `.build` block. `block_label` names the owning
/// block in diagnostics.
fn validateSteps(plugin_name: []const u8, block_label: []const u8, steps: []const Step) !void {
    for (steps, 0..) |step, i| {
        if (!isSafeStepName(step.name)) {
            diag(
                "plugin '{s}' {s} step #{d} has an invalid name '{s}' ([A-Za-z0-9_-], 1..64 chars)",
                .{ plugin_name, block_label, i, step.name },
            );
            return error.PluginBuildBadStepName;
        }
        if (step.command.len == 0) {
            diag("plugin '{s}' {s} step '{s}' declares an empty command", .{ plugin_name, block_label, step.name });
            return error.PluginBuildEmptyCommand;
        }
        for (step.command) |arg| {
            validatePlaceholders(arg) catch {
                diag(
                    "plugin '{s}' {s} step '{s}' argv contains an unknown placeholder or stray brace in \"{s}\"\n" ++
                        "  the placeholder set is exactly: {{cache}}, {{package}}, {{target}}, {{staticlib:NAME}}",
                    .{ plugin_name, block_label, step.name, arg },
                );
                return error.PluginBuildUnknownPlaceholder;
            };
        }
        if (step.cwd) |c| {
            // cwd is a package-relative LITERAL: placeholders make no sense
            // ({package} is implied, {cache} would leave the package —
            // against the posture) and read as escape attempts.
            if (!isSafeRelPath(c) or std.mem.indexOfScalar(u8, c, '{') != null) {
                diag(
                    "plugin '{s}' {s} step '{s}' cwd '{s}' is not a plain package-relative path\n" ++
                        "  (no absolute paths, no '..', no '\\', no placeholders — commands run inside the staged package)",
                    .{ plugin_name, block_label, step.name, c },
                );
                return error.PluginBuildUnsafePath;
            }
        }
        switch (step.link) {
            .none => if (step.artifact != null) {
                diag(
                    "plugin '{s}' {s} step '{s}' declares an artifact but .link = .none — nothing would consume it\n" ++
                        "  (set .link = .static_lib / .object, or drop .artifact)",
                    .{ plugin_name, block_label, step.name },
                );
                return error.PluginBuildArtifactWithoutLink;
            },
            .object, .static_lib => if (step.artifact == null) {
                diag(
                    "plugin '{s}' {s} step '{s}' has .link = .{s} but no .artifact to link",
                    .{ plugin_name, block_label, step.name, @tagName(step.link) },
                );
                return error.PluginBuildMissingArtifact;
            },
        }
        if (step.artifact) |a| {
            validatePlaceholders(a) catch {
                diag(
                    "plugin '{s}' {s} step '{s}' artifact \"{s}\" contains an unknown placeholder or stray brace",
                    .{ plugin_name, block_label, step.name, a },
                );
                return error.PluginBuildUnknownPlaceholder;
            };
            const rest: []const u8 = if (std.mem.startsWith(u8, a, PLACEHOLDER_CACHE ++ "/"))
                a[PLACEHOLDER_CACHE.len + 1 ..]
            else if (std.mem.startsWith(u8, a, PLACEHOLDER_PACKAGE ++ "/"))
                a[PLACEHOLDER_PACKAGE.len + 1 ..]
            else {
                diag(
                    "plugin '{s}' {s} step '{s}' artifact \"{s}\" must be rooted at {{cache}}/ or {{package}}/\n" ++
                        "  (artifacts stay inside the plugin's staged package or its build-cache dir)",
                    .{ plugin_name, block_label, step.name, a },
                );
                return error.PluginBuildBadArtifactRoot;
            };
            // The tail must be a plain relative path whose only legal
            // placeholder is `{staticlib:NAME}` (a `{cache}` mid-path
            // would double-substitute) — `isSafeArtifactTail`.
            if (!isSafeArtifactTail(rest)) {
                diag(
                    "plugin '{s}' {s} step '{s}' artifact \"{s}\" escapes its root or nests a placeholder",
                    .{ plugin_name, block_label, step.name, a },
                );
                return error.PluginBuildUnsafePath;
            }
        }
        if (!step.system_libs.isEmpty()) {
            if (step.link == .none) {
                diag(
                    "plugin '{s}' {s} step '{s}' declares .system_libs but .link = .none — nothing is linked, so nothing needs system libs",
                    .{ plugin_name, block_label, step.name },
                );
                return error.PluginBuildSystemLibsWithoutLink;
            }
            inline for (@typeInfo(SystemLibs).@"struct".field_names) |f_name| {
                for (@field(step.system_libs, f_name)) |lib| {
                    if (!isSafeSystemLibName(lib)) {
                        diag(
                            "plugin '{s}' {s} step '{s}' .system_libs.{s} names an invalid library \"{s}\" ([A-Za-z0-9_.+-], 1..64 chars)",
                            .{ plugin_name, block_label, step.name, f_name, lib },
                        );
                        return error.PluginBuildBadSystemLibName;
                    }
                }
            }
        }
        if (step.library_paths.len > 0) {
            if (step.link == .none) {
                diag(
                    "plugin '{s}' {s} step '{s}' declares .library_paths but .link = .none — nothing is linked, so nothing needs search paths",
                    .{ plugin_name, block_label, step.name },
                );
                return error.PluginBuildLibraryPathsWithoutLink;
            }
            for (step.library_paths) |lp| {
                // Each entry is EITHER the whole-entry {crystal_env:VAR}
                // token OR a plain literal path — no other placeholder, no
                // stray braces (a mid-path token would splice a LIST into
                // one path).
                if (isCrystalEnvToken(lp)) continue;
                if (lp.len == 0 or std.mem.indexOfAny(u8, lp, "{}") != null or
                    std.mem.indexOfScalar(u8, lp, 0) != null)
                {
                    diag(
                        "plugin '{s}' {s} step '{s}' .library_paths entry \"{s}\" is neither a plain path nor a whole {{crystal_env:VAR}} token",
                        .{ plugin_name, block_label, step.name, lp },
                    );
                    return error.PluginBuildBadLibraryPath;
                }
            }
        }
        for (step.os) |o| {
            const known = blk: {
                inline for (@typeInfo(SystemLibs).@"struct".field_names) |f_name| {
                    if (std.mem.eql(u8, o, f_name)) break :blk true;
                }
                break :blk false;
            };
            if (!known) {
                diag(
                    "plugin '{s}' {s} step '{s}' names unknown os \"{s}\" (known: linux, macos, windows)",
                    .{ plugin_name, block_label, step.name, o },
                );
                return error.PluginBuildUnknownOs;
            }
        }
        for (step.platforms) |p| {
            // A removed target (`ios`, #951) is accepted so a released
            // plugin keeps loading, but the entry can never match a
            // platform: `.platforms` is still the step's REQUIRED list, so
            // `generate` fails (`PluginBuildUnsupportedPlatform`) on any
            // platform the step does not list. A step that lists only
            // removed targets therefore fails every generate.
            if (removed_targets.lookup(p)) |r| {
                if (!removed_targets.firstTime(&.{ "build_step", plugin_name, block_label, step.name, p })) continue;
                var buf: [512]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                writeRemovedPlatformWarning(&w, plugin_name, block_label, step.name, r) catch {};
                std.log.warn("labelle: {s}", .{w.buffered()});
                continue;
            }
            const known = blk: {
                inline for (@typeInfo(config.Platform).@"enum".field_names) |f_name| {
                    if (std.mem.eql(u8, p, f_name)) break :blk true;
                }
                break :blk false;
            };
            if (!known) {
                diag(
                    "plugin '{s}' {s} step '{s}' names unknown platform \"{s}\" (known: desktop, android, wasm)",
                    .{ plugin_name, block_label, step.name, p },
                );
                return error.PluginBuildUnknownPlatform;
            }
        }
    }
}

/// The warning for a step whose `.platforms` lists a removed target (#951).
pub fn writeRemovedPlatformWarning(
    w: *std.Io.Writer,
    plugin_name: []const u8,
    block_label: []const u8,
    step_name: []const u8,
    r: removed_targets.Removed,
) std.Io.Writer.Error!void {
    try w.print("plugin '{s}' {s} step '{s}' lists platform \"{s}\", which can no longer match: ", .{ plugin_name, block_label, step_name, r.name });
    try removed_targets.writeReason(w, r);
    try w.print(
        " The step still requires one of the other platforms it lists, so generating for any platform it does not list fails. " ++
            "Remove \"{s}\" from the step's `.platforms`.",
        .{r.name},
    );
}

/// `loadFromDir` over an in-memory manifest source (the file-less seam the
/// unit tests drive). `manifest_path` is diagnostics-only.
pub fn loadFromSource(
    allocator: std.mem.Allocator,
    source: [:0]const u8,
    plugin_name: []const u8,
    manifest_path: []const u8,
) !?BuildSteps {
    var parsed_zon = try parseManifestZon(allocator, source, plugin_name, manifest_path);
    defer parsed_zon.deinit(allocator);

    // Locate the root struct's `build` field. Non-struct roots and absent
    // keys are both "no build steps".
    const build_node = rootStructField(parsed_zon.zoir, "build") orelse return null;

    const parsed = try parseStrictSubtree(
        ZonBuildBlock,
        allocator,
        parsed_zon,
        build_node,
        plugin_name,
        manifest_path,
        ".build",
        ".build = .{{ .steps = .{{ .{{ .name, .command, .cwd, .artifact, .link, .system_libs, .platforms }}, … }} }}",
    );
    errdefer zon_owned.free(allocator, parsed);

    try validateSteps(plugin_name, ".build", parsed.steps);

    if (parsed.steps.len == 0) {
        // `.build = .{}` / empty steps: a declared no-op. Free and treat as
        // absent so downstream wiring (and its byte-identity invariant)
        // never sees an empty entry.
        zon_owned.free(allocator, parsed);
        return null;
    }

    return BuildSteps{ .steps = parsed.steps, .allocator = allocator };
}

/// `loadFromDir` via the plugin-cache resolution path (the shape root.zig
/// uses; mirrors `plugin_manifest.loadOptional`).
pub fn loadOptional(
    allocator: std.mem.Allocator,
    plugin: config.PluginDep,
    project_dir: []const u8,
) !?BuildSteps {
    const plugin_dir = try cache.resolvePlugin(allocator, plugin, project_dir);
    defer allocator.free(plugin_dir);
    return loadFromDir(allocator, plugin_dir, plugin.name);
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn loadSrc(src: [:0]const u8) !?BuildSteps {
    return loadFromSource(testing.allocator, src, "fixture", "<test>/plugin.labelle");
}

test "loadFromSource: manifest without .build → null" {
    const result = try loadSrc(
        \\.{ .name = "fixture", .manifest_version = 1 }
    );
    try testing.expect(result == null);
}

test "loadFromSource: parses the ticket's cargo shape" {
    var steps = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "cargo-lib",
        \\               .command = .{ "cargo", "build", "--release", "--target-dir", "{cache}" },
        \\               .cwd = "native",
        \\               .artifact = "{cache}/release/libfoo.a",
        \\               .link = .static_lib },
        \\        },
        \\    },
        \\}
    )).?;
    defer steps.deinit();

    try testing.expectEqual(@as(usize, 1), steps.steps.len);
    const s = steps.steps[0];
    try testing.expectEqualStrings("cargo-lib", s.name);
    try testing.expectEqual(@as(usize, 5), s.command.len);
    try testing.expectEqualStrings("cargo", s.command[0]);
    try testing.expectEqualStrings("{cache}", s.command[4]);
    try testing.expectEqualStrings("native", s.cwd.?);
    try testing.expectEqualStrings("{cache}/release/libfoo.a", s.artifact.?);
    try testing.expectEqual(LinkMode.static_lib, s.link);
    try testing.expectEqual(@as(usize, 0), s.platforms.len);
}

test "loadFromSource: unknown key inside a step hard-fails (strict subtree parse)" {
    // `.artifcat` (typo) would silently drop the link wiring under the
    // manifest-level `ignore_unknown_fields = true` — the exact silent
    // no-op the strict subtree parse exists to reject.
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "true" }, .artifcat = "{cache}/x.a" },
        \\        },
        \\    },
        \\}
    );
    try testing.expectError(error.PluginBuildParseError, result);
}

test "loadFromSource: unknown key on the .build block itself hard-fails" {
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .stepz = .{} },
        \\}
    );
    try testing.expectError(error.PluginBuildParseError, result);
}

test "loadFromSource: manifest-level unknown keys still parse (forward-compat untouched)" {
    // The strictness is scoped to the `.build` SUBTREE — a future
    // manifest-level key next to `.build` must keep loading (the
    // plugin_manifest.zig forward-compat contract).
    var steps = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .some_future_key = "ignored",
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "true" } },
        \\        },
        \\    },
        \\}
    )).?;
    defer steps.deinit();
    try testing.expectEqual(@as(usize, 1), steps.steps.len);
}

test "loadFromSource: unknown placeholder in argv rejected" {
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "tool", "--out={cachce}/x" } },
        \\        },
        \\    },
        \\}
    );
    try testing.expectError(error.PluginBuildUnknownPlaceholder, result);
}

test "loadFromSource: stray closing brace in argv rejected" {
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "tool", "weird}arg" } },
        \\        },
        \\    },
        \\}
    );
    try testing.expectError(error.PluginBuildUnknownPlaceholder, result);
}

test "loadFromSource: cwd path escapes rejected (.., absolute, placeholder)" {
    inline for (.{ "\"../sibling\"", "\"/abs/path\"", "\"{cache}\"" }) |bad_cwd| {
        const src =
            \\.{
            \\    .name = "fixture",
            \\    .manifest_version = 1,
            \\    .build = .{
            \\        .steps = .{
            \\            .{ .name = "s", .command = .{ "true" }, .cwd =
        ++ " " ++ bad_cwd ++ " },\n" ++
            \\        },
            \\    },
            \\}
        ;
        const result = loadSrc(src);
        try testing.expectError(error.PluginBuildUnsafePath, result);
    }
}

test "loadFromSource: artifact must be rooted at {cache}/ or {package}/" {
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "true" }, .artifact = "release/libfoo.a", .link = .static_lib },
        \\        },
        \\    },
        \\}
    );
    try testing.expectError(error.PluginBuildBadArtifactRoot, result);
}

test "loadFromSource: artifact tail escaping its root rejected" {
    const result = loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/../outside.a", .link = .static_lib },
        \\        },
        \\    },
        \\}
    );
    try testing.expectError(error.PluginBuildUnsafePath, result);
}

test "loadFromSource: link without artifact / artifact without link rejected" {
    try testing.expectError(error.PluginBuildMissingArtifact, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .link = .static_lib } } },
        \\}
    ));
    try testing.expectError(error.PluginBuildArtifactWithoutLink, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/x.a" } } },
        \\}
    ));
}

test "loadFromSource: empty command rejected; empty steps → null (declared no-op)" {
    try testing.expectError(error.PluginBuildEmptyCommand, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{} } } },
        \\}
    ));
    try testing.expect((try loadSrc(
        \\.{ .name = "fixture", .manifest_version = 1, .build = .{} }
    )) == null);
    try testing.expect((try loadSrc(
        \\.{ .name = "fixture", .manifest_version = 1, .build = .{ .steps = .{} } }
    )) == null);
}

test "loadFromSource: bad step name and unknown platform rejected" {
    try testing.expectError(error.PluginBuildBadStepName, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "has space", .command = .{ "true" } } } },
        \\}
    ));
    try testing.expectError(error.PluginBuildUnknownPlatform, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .platforms = .{ "amiga" } } } },
        \\}
    ));
}

test "loadFromSource: a step listing the removed ios platform loads; its other platforms still gate generate (#951)" {
    const loaded = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .platforms = .{ "ios", "android" } } } },
        \\}
    )) orelse return error.TestExpectedBuild;
    var steps = loaded;
    defer steps.deinit();
    const s = steps.steps[0];
    // `.platforms` stays the REQUIRED list: android passes, the rest are
    // refused (root.zig turns false into PluginBuildUnsupportedPlatform).
    try testing.expect(stepAllowsPlatform(s, .android));
    try testing.expect(!stepAllowsPlatform(s, .desktop));
    try testing.expect(!stepAllowsPlatform(s, .wasm));

    // A step that lists ONLY ios loads, but no platform satisfies it.
    var ios_only = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .platforms = .{ "ios" } } } },
        \\}
    )) orelse return error.TestExpectedBuild;
    defer ios_only.deinit();
    inline for (@typeInfo(config.Platform).@"enum".field_names) |name| {
        try testing.expect(!stepAllowsPlatform(ios_only.steps[0], @field(config.Platform, name)));
    }

    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeRemovedPlatformWarning(&w, "box", ".build", "s", removed_targets.lookup("ios").?);
    try testing.expectEqualStrings(
        "plugin 'box' .build step 's' lists platform \"ios\", which can no longer match: the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm. The step still requires one of the other platforms it lists, so generating for any platform it does not list fails. Remove \"ios\" from the step's `.platforms`.",
        w.buffered(),
    );
}

test "stepAllowsPlatform: empty allowlist = all; named list gates" {
    const open = Step{ .name = "s", .command = &.{"true"} };
    try testing.expect(stepAllowsPlatform(open, .desktop));
    try testing.expect(stepAllowsPlatform(open, .wasm));

    const desktop_only = Step{
        .name = "s",
        .command = &.{"true"},
        .platforms = &.{"desktop"},
    };
    try testing.expect(stepAllowsPlatform(desktop_only, .desktop));
    try testing.expect(!stepAllowsPlatform(desktop_only, .android));
    try testing.expect(!stepAllowsPlatform(desktop_only, .wasm));
}

test "isSafeRelPath: accepts nested relative, rejects escapes" {
    try testing.expect(isSafeRelPath("native"));
    try testing.expect(isSafeRelPath("native/gen"));
    try testing.expect(!isSafeRelPath(""));
    try testing.expect(!isSafeRelPath("/abs"));
    try testing.expect(!isSafeRelPath("a//b"));
    try testing.expect(!isSafeRelPath("a/"));
    try testing.expect(!isSafeRelPath(".."));
    try testing.expect(!isSafeRelPath("a/../b"));
    try testing.expect(!isSafeRelPath("."));
    try testing.expect(!isSafeRelPath("a\\b"));
    try testing.expect(!isSafeRelPath("C:/x"));
}

test "validatePlaceholders: accepts the closed set, rejects everything else" {
    try validatePlaceholders("plain");
    try validatePlaceholders("{cache}/release/{target}/lib.a");
    try validatePlaceholders("{package}");
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{oops}"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{cache"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("cache}"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{{cache}}"));
}

test "placeholderAt/validatePlaceholders: the parameterized {staticlib:NAME} form" {
    // Well-formed: full-token span returned, NAME extractable.
    const ph = placeholderAt("x{staticlib:labelle_rust_scripts}y", 1).?;
    try testing.expectEqualStrings("{staticlib:labelle_rust_scripts}", ph);
    try testing.expect(isStaticlibPlaceholder(ph));
    try testing.expectEqualStrings("labelle_rust_scripts", staticlibName(ph));
    try validatePlaceholders("{cache}/release/{staticlib:foo}");
    try testing.expect(containsStaticlibPlaceholder("-femit-bin={cache}/{staticlib:adder}"));
    try testing.expect(!containsStaticlibPlaceholder("{cache}/release/libfoo.a"));

    // Malformed NAMEs are NOT placeholders — the closed-language rule.
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{staticlib:}"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{staticlib:bad name}"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{staticlib:a/b}"));
    try testing.expectError(error.PluginBuildUnknownPlaceholder, validatePlaceholders("{staticlib:unclosed"));
}

test "isSafeArtifactTail: staticlib tokens are filename content; every other brace stays rejected" {
    // Identical to isSafeRelPath for token-less tails…
    try testing.expect(isSafeArtifactTail("release/libfoo.a"));
    try testing.expect(!isSafeArtifactTail(""));
    try testing.expect(!isSafeArtifactTail("/abs"));
    try testing.expect(!isSafeArtifactTail("a//b"));
    try testing.expect(!isSafeArtifactTail("a/"));
    try testing.expect(!isSafeArtifactTail(".."));
    try testing.expect(!isSafeArtifactTail("a/../b"));
    try testing.expect(!isSafeArtifactTail("a\\b"));
    try testing.expect(!isSafeArtifactTail("C:/x"));
    // …plus the token as ordinary content…
    try testing.expect(isSafeArtifactTail("release/{staticlib:labelle_rust_scripts}"));
    try testing.expect(isSafeArtifactTail("{staticlib:x}"));
    // …while the exact-token placeholders stay banned mid-path (a nested
    // {cache} would double-substitute), as do stray braces.
    try testing.expect(!isSafeArtifactTail("a/{cache}/x"));
    try testing.expect(!isSafeArtifactTail("a/{target}.a"));
    try testing.expect(!isSafeArtifactTail("a/{oops}"));
    try testing.expect(!isSafeArtifactTail("a}b"));
}

test "loadFromSource: the rust cargo shape — {staticlib:NAME} artifact + per-OS system_libs" {
    // A cargo staticlib: platform gate, staticlib-token artifact, Linux
    // final-link libs.
    var steps = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\        .steps = .{
        \\            .{ .name = "cargo-scripts",
        \\               .command = .{ "cargo", "build", "--release", "--locked", "--target-dir", "{cache}" },
        \\               .artifact = "{cache}/release/{staticlib:labelle_rust_scripts}",
        \\               .link = .static_lib,
        \\               .system_libs = .{ .linux = .{ "gcc_s", "util", "rt", "pthread", "m", "dl" } },
        \\               .platforms = .{"desktop"} },
        \\        },
        \\    },
        \\}
    )).?;
    defer steps.deinit();

    const s = steps.steps[0];
    try testing.expectEqualStrings("{cache}/release/{staticlib:labelle_rust_scripts}", s.artifact.?);
    try testing.expectEqual(@as(usize, 6), s.system_libs.linux.len);
    try testing.expectEqualStrings("gcc_s", s.system_libs.linux[0]);
    try testing.expectEqual(@as(usize, 0), s.system_libs.macos.len);
    try testing.expectEqual(@as(usize, 0), s.system_libs.windows.len);
}

test "loadFromSource: system_libs on a link-less step / bad lib names / unknown OS keys rejected" {
    // Libs without a linked artifact: nothing would consume them.
    try testing.expectError(error.PluginBuildSystemLibsWithoutLink, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .system_libs = .{ .linux = .{ "m" } } } } },
        \\}
    ));
    // A lib name that could escape the emitted linkSystemLibrary("…").
    try testing.expectError(error.PluginBuildBadSystemLibName, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/x.a", .link = .static_lib, .system_libs = .{ .linux = .{ "bad lib" } } } } },
        \\}
    ));
    // The OS vocabulary is closed (strict subtree): `.linix` hard-fails.
    try testing.expectError(error.PluginBuildParseError, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/x.a", .link = .static_lib, .system_libs = .{ .linix = .{ "m" } } } } },
        \\}
    ));
}

test "loadFromSource: the crystal shape — .os, artifact-less intermediate, {crystal_target}, .library_paths" {
    // A desktop-gated artifact-less crystal-build step plus per-OS
    // localization steps carrying the object artifact, the crystal env
    // library paths, and the per-OS system libs.
    var lb = (try loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{
        \\            .steps = .{
        \\                .{ .name = "crystal-build",
        \\                   .command = .{ "crystal", "build", "--release", "--cross-compile", "--target", "{crystal_target}", "{package}/native-crystal/src/main.cr", "-o", "{cache}/labelle_crystal_scripts" },
        \\                   .os = .{ "macos", "linux" },
        \\                   .platforms = .{"desktop"} },
        \\                .{ .name = "localize-main-macos",
        \\                   .command = .{ "ld", "-r", "{cache}/labelle_crystal_scripts.o", "-o", "{cache}/labelle_crystal_scripts_lib.o", "-exported_symbols_list", "{package}/native-crystal/exported_symbols_macos.txt" },
        \\                   .artifact = "{cache}/labelle_crystal_scripts_lib.o",
        \\                   .link = .object,
        \\                   .os = .{"macos"},
        \\                   .system_libs = .{ .macos = .{ "gc", "iconv", "pcre2-8" } },
        \\                   .library_paths = .{"{crystal_env:CRYSTAL_LIBRARY_PATH}"},
        \\                   .platforms = .{"desktop"} },
        \\                .{ .name = "localize-main-linux",
        \\                   .command = .{ "objcopy", "--keep-global-symbols={package}/native-crystal/exported_symbols_linux.txt", "{cache}/labelle_crystal_scripts.o", "{cache}/labelle_crystal_scripts_lib.o" },
        \\                   .artifact = "{cache}/labelle_crystal_scripts_lib.o",
        \\                   .link = .object,
        \\                   .os = .{"linux"},
        \\                   .system_libs = .{ .linux = .{ "gc", "pcre2-8", "gcc_s", "pthread", "dl", "rt", "m" } },
        \\                   .library_paths = .{"{crystal_env:CRYSTAL_LIBRARY_PATH}"},
        \\                   .platforms = .{"desktop"} },
        \\            },
        \\    },
        \\}
    )).?;
    defer lb.deinit();

    try testing.expectEqual(@as(usize, 3), lb.steps.len);
    // Artifact-less intermediate: link .none, no artifact — chained only.
    try testing.expectEqual(LinkMode.none, lb.steps[0].link);
    try testing.expect(lb.steps[0].artifact == null);
    try testing.expectEqual(@as(usize, 2), lb.steps[0].os.len);
    // Per-OS localization variants.
    try testing.expectEqualStrings("macos", lb.steps[1].os[0]);
    try testing.expectEqualStrings("linux", lb.steps[2].os[0]);
    try testing.expectEqual(LinkMode.object, lb.steps[1].link);
    try testing.expect(isCrystalEnvToken(lb.steps[1].library_paths[0]));
    try testing.expectEqualStrings("CRYSTAL_LIBRARY_PATH", crystalEnvVar(lb.steps[1].library_paths[0]));

    // OS-filter semantics over the parsed steps.
    try testing.expect(stepAllowsOs(lb.steps[0], .macos));
    try testing.expect(stepAllowsOs(lb.steps[0], .linux));
    try testing.expect(!stepAllowsOs(lb.steps[0], .windows));
    try testing.expect(stepAllowsOs(lb.steps[1], .macos));
    try testing.expect(!stepAllowsOs(lb.steps[1], .linux));
    try testing.expect(!stepAllowsOs(lb.steps[2], .macos));
    try testing.expect(stepAllowsOs(lb.steps[2], .linux));
}

test "loadFromSource: unknown .os values and misused .library_paths rejected" {
    try testing.expectError(error.PluginBuildUnknownOs, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .os = .{ "beos" } } } },
        \\}
    ));
    // library_paths without a linked artifact: nothing consumes them.
    try testing.expectError(error.PluginBuildLibraryPathsWithoutLink, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .library_paths = .{ "/opt/lib" } } } },
        \\}
    ));
    // Entries must be a whole {crystal_env:VAR} token or a plain path —
    // never a mid-path token or another placeholder.
    try testing.expectError(error.PluginBuildBadLibraryPath, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/x.a", .link = .static_lib, .library_paths = .{ "{cache}/libs" } } } },
        \\}
    ));
    try testing.expectError(error.PluginBuildBadLibraryPath, loadSrc(
        \\.{
        \\    .name = "fixture",
        \\    .manifest_version = 1,
        \\    .build = .{ .steps = .{ .{ .name = "s", .command = .{ "true" }, .artifact = "{cache}/x.a", .link = .static_lib, .library_paths = .{ "pre{crystal_env:CRYSTAL_LIBRARY_PATH}" } } } },
        \\}
    ));
}

test "isCrystalEnvToken/crystalEnvVar: whole-entry exact form only" {
    try testing.expect(isCrystalEnvToken("{crystal_env:CRYSTAL_LIBRARY_PATH}"));
    try testing.expectEqualStrings("CRYSTAL_LIBRARY_PATH", crystalEnvVar("{crystal_env:CRYSTAL_LIBRARY_PATH}"));
    try testing.expect(!isCrystalEnvToken("{crystal_env:}"));
    try testing.expect(!isCrystalEnvToken("{crystal_env:lower}"));
    try testing.expect(!isCrystalEnvToken("{crystal_env:CRYSTAL_LIBRARY_PATH}/sub"));
    try testing.expect(!isCrystalEnvToken("/opt/lib"));
    try testing.expect(!isCrystalEnvToken("{crystal_env:UNCLOSED"));
}

test "appendCrystalPathEntries: the crystal_lib_paths reference split — colon list, trim, skip empties" {
    const allocator = testing.allocator;
    var out: std.ArrayList([]const u8) = .empty;
    defer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    // Multi-entry with a trailing newline (the `crystal env` output shape)
    // and an empty segment — the naive whole-value addLibraryPath trap.
    try appendCrystalPathEntries(allocator, "/custom/libs::/opt/crystal/lib\n", &out);
    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqualStrings("/custom/libs", out.items[0]);
    try testing.expectEqualStrings("/opt/crystal/lib", out.items[1]);

    // Single-dir installs (brew) stay one entry; blank input adds none.
    try appendCrystalPathEntries(allocator, " /opt/homebrew/lib \n", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqualStrings("/opt/homebrew/lib", out.items[2]);
    try appendCrystalPathEntries(allocator, "\n", &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
}

test "placeholderAt/validatePlaceholders: {crystal_target} is an exact argv token; artifact tails still reject it" {
    try testing.expectEqualStrings(PLACEHOLDER_CRYSTAL_TARGET, placeholderAt("--target={crystal_target}", 9).?);
    try validatePlaceholders("{crystal_target}");
    // Artifact tails allow only {staticlib:NAME} content.
    try testing.expect(!isSafeArtifactTail("release/{crystal_target}.o"));
}

test "loadFromDir: reads plugin.labelle from a real dir; missing file → null" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try testing.expect((try loadFromDir(testing.allocator, tmp_path, "fixture")) == null);

    {
        var f = try tmp.dir.createFile(io, "plugin.labelle", .{});
        defer f.close(io);
        try f.writeStreamingAll(io,
            \\.{
            \\    .name = "fixture",
            \\    .manifest_version = 1,
            \\    .build = .{
            \\        .steps = .{
            \\            .{ .name = "mk", .command = .{ "true" } },
            \\        },
            \\    },
            \\}
        );
    }
    var steps = (try loadFromDir(testing.allocator, tmp_path, "fixture")).?;
    defer steps.deinit();
    try testing.expectEqualStrings("mk", steps.steps[0].name);
}
