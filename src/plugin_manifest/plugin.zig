//! Plugin manifest (`plugin.labelle`) support, extracted from
//! `plugin_manifest.zig` (behavior-preserving split, mirrors #539).
//!
//! Reads `plugin.labelle` from a plugin directory, validates it against
//! the project's plugin declaration, and exposes the convention
//! directories the generator should copy/scan in addition to the
//! hardcoded ones.
//!
//! See `docs/RFC-plugin-manifest.md` for the design and rationale.
//! Re-exported unchanged from the `plugin_manifest.zig` barrel.
const std = @import("std");
const zon_owned = @import("../zon_owned.zig");
const config = @import("../config.zig");
const cache = @import("../cache.zig");
const common = @import("common.zig");
const language_policy = @import("../language_policy.zig");
const plugin_params = @import("../plugin_params.zig");
const plugin_build_options = @import("../plugin_build_options.zig");

// v2 adds CLI-owned provider commands/hooks; runtime declarations keep their
// existing meaning. Pack manifests retain their independent v1 version gate.
const SUPPORTED_MANIFEST_VERSION = common.SUPPORTED_PLUGIN_MANIFEST_VERSION;
const RESERVED_DIR_NAMES = common.RESERVED_DIR_NAMES;
const isReservedDirName = common.isReservedDirName;
const isSafeDirName = common.isSafeDirName;

pub const ConventionDirMode = enum {
    /// Copy every file matching `extension` from <game>/<name>/ to
    /// <target>/<name>/, then scan the file stems. Mirrors the
    /// existing `scanner.copyAndScan` path used for components,
    /// hooks, events, enums, prefabs, scenes, scripts, views, gizmos.
    copy_and_scan,
    /// Copy every file from <game>/<name>/ to <target>/<name>/
    /// recursively, no scanning. Mirrors `scanner.copyDirRecursive`
    /// used for assets/.
    copy_only,
    /// Like `copy_and_scan`, but the source directory is inside the
    /// **plugin's** cached package, not the consuming game's tree.
    /// Copies <plugin>/<name>/** into <target>/<name>/ and scans the
    /// file stems with `extension`. Enables a plugin to ship its own
    /// scripts, hooks, or other scanned assets that become part of the
    /// generated build alongside the game's own.
    ///
    /// See RFC-plugin-controllers §migration step 1 — pathfinder will
    /// use this mode to ship `libs/pathfinder/scripts/playing/01_advance.zig`
    /// as a 5-line per-frame bridge that every consuming game
    /// automatically picks up.
    ship_from_plugin,
};

pub const ConventionDir = struct {
    name: []const u8,
    /// File extension to scan (e.g. ".zig"). Required when
    /// `mode == .copy_and_scan`. Ignored / left null when
    /// `mode == .copy_only`.
    extension: ?[]const u8 = null,
    mode: ConventionDirMode,
};

/// How a language's game sources reach the built binary
/// (RFC-LANGUAGE-PLUGINS rev 17 §7). `.embedded` = an in-process VM
/// (`@embedFile` + registerScript: lua, ruby, typescript); `.native` =
/// compiled and linked (rust, crystal). The declare phase reads it only
/// for messaging — the declare MECHANISM is the same for both (see
/// `DeclareCapability`).
pub const LanguageKind = enum { embedded, native };

/// A language's declare-tool capability (RFC-LANGUAGE-PLUGINS rev 17 §7).
/// IDENTICAL shape for embedded and native languages — no per-mechanism
/// discriminant: the assembler builds `tool` via `zig build <tool>` in the
/// plugin package, runs it passing the declaration files + a persistent
/// per-project cache dir, and reads schema JSON from stdout. What the tool
/// does with the cache dir is opaque (an embedded VM ignores it; a native
/// probe uses it as a cargo target-dir). `dir` is the tool's source
/// directory — its presence in the resolved pin gates the capability
/// (older pins without it skip gracefully). `events` is the self-describing
/// capability that replaces the assembler's `events_min_pin` table: present
/// and true ⇒ the tool records `events/*` declarations.
pub const DeclareCapability = struct {
    tool: []const u8,
    dir: []const u8,
    events: bool = false,
};

/// One `(os, arch)` platform pin inside a `.transpile` capability
/// (RFC-LANGUAGE-PLUGINS rev 18 §7). `os`/`arch` are the host tuple the
/// assembler matches against (spellings: os ∈ {macos, linux, windows};
/// arch ∈ {aarch64, x86_64} — the zig `@tagName` forms). `platform` is the
/// registry package suffix filled into the `.fetch_url` `{platform}`
/// placeholder (e.g. `darwin-arm64`). `binary` is the in-tarball path to
/// the tool executable (`lib/tsc`, `lib/tsc.exe`), package-wrapper stripped.
/// `sha512` is the tarball's digest as RAW base64 (npm `dist.integrity`
/// with its `sha512-` SRI prefix stripped). It is `?` in the SCHEMA only so
/// a hash-less pin PARSES and the assembler can refuse it with a pointed
/// generate error ("agnosticism with integrity", rev 18) rather than an
/// opaque ZON "missing field" — a real pin MUST carry it.
pub const TranspilePlatform = struct {
    os: []const u8,
    arch: []const u8,
    platform: []const u8,
    binary: []const u8,
    sha512: ?[]const u8 = null,
};

/// A language's transpile-toolchain FETCH PIN (RFC-LANGUAGE-PLUGINS rev 18
/// §7 "Transpile fetch-pin contract"). The one non-agnostic table the
/// assembler used to hardcode (`scripting_transpile.zig`'s `TSC_VERSION` /
/// `TSC_PLATFORMS`), relocated to the manifest of the package that owns the
/// toolchain. `emits` is the transpiled extension (`js`); `toolchain` names
/// the tool identity (the assembler's shared-cache segment); `version` is
/// the exact published pin; `fetch_url` is a template with `{platform}` /
/// `{version}` placeholders; `platforms` is one pin per host `(os, arch)`.
/// The assembler consumes this GENERICALLY: select the host row, REFUSE a
/// hash-less pin, fetch → verify-sha512 → safe-extract → run. It never
/// learns anything tsc-specific beyond "a toolchain fetched-and-verified
/// per its rows". The tsconfig codegen, the `.ts`↔`.js` collision gate and
/// the `<binary> -p` invocation are NOT described here — they stay
/// assembler-owned codegen (the RFC's "honest boundary" residue).
pub const TranspileCapability = struct {
    emits: []const u8,
    toolchain: []const u8,
    version: []const u8,
    fetch_url: []const u8,
    platforms: []const TranspilePlatform = &.{},
};

/// One row of the manifest `.languages` capability table
/// (RFC-LANGUAGE-PLUGINS rev 17 §7). Everything the assembler knows per
/// language: name, source extensions, embed `kind`, the native crate's
/// module root (native only), a `declare` capability (when the language
/// supports declared components/events), and a `transpile` capability (rev
/// 18 — when the language's sources are transpiled at generate). The
/// assembler reads these GENERICALLY (it never learns "rust"/"cargo"/"tsc");
/// a language that omits a capability simply has no such phase. Unknown row
/// keys are tolerated by the manifest-wide `ignore_unknown_fields` parse, so
/// a new capability never breaks a bystander assembler.
pub const LanguageRow = struct {
    name: []const u8,
    extensions: []const []const u8 = &.{},
    kind: LanguageKind,
    /// The filename the author places at the script dir root that becomes
    /// the native crate's module root (`mod.rs`, `game.cr`). NATIVE rows
    /// only — its absence at generate is a pointed error naming the
    /// convention. Null for embedded languages (`.embedded` never stages a
    /// crate).
    module_root: ?[]const u8 = null,
    /// The PLUGIN-crate-relative directory the assembler links the game's
    /// script sources OVER, replacing the plugin's shipped placeholder
    /// module (rust `native/src/game`, crystal `native-crystal/src/game`) —
    /// RFC-LANGUAGE-PLUGINS rev 19 §7 "Native wiring contract" (B1). NATIVE
    /// rows only; it is genuinely the *plugin's* crate layout (differs per
    /// language/plugin), so the assembler must be told it rather than
    /// hardcode a convention. A `.native` row DECLARING `.stage_subdir` is
    /// the pinned manifest's claim to ship that crate — a missing crate is
    /// then a packaging error naming the pin (B2), no version compare. Null
    /// for embedded languages.
    stage_subdir: ?[]const u8 = null,
    declare: ?DeclareCapability = null,
    transpile: ?TranspileCapability = null,
    /// RUNTIME-OUTPUT capability (labelle-assembler#619, migrated from
    /// #644's `language == "csharp"` decision): true when this language's
    /// link-less `.language_builds` outputs ARE the runtime payload — a
    /// host LOADS them at runtime (the CoreCLR/hostfxr contract), nothing is
    /// linked. When set (and the plugin is the scripting plugin, and every
    /// step is link-less), the generated build.zig stages the publish
    /// `{cache}` beside the installed exe and points the run step's
    /// assembly-dir env at it (`scripting_csharp.stagesRuntimeOutputs` +
    /// `build_zig.zig`). A future runtime-loaded language declares this in
    /// its row — zero assembler changes. Frozen fallback: csharp
    /// (`scripting_csharp.frozenRuntimeOutput`), for the shipped csharp
    /// manifest that predates this capability. Default false → byte-identical.
    runtime_output: bool = false,
    /// TOOLCHAIN-PROBE opt-in (labelle-assembler#619, migrated from #644's
    /// csharp-scoped `ensureStepToolsOnPath` call): true when the assembler
    /// should PATH-probe this language's selected `.language_builds` argv[0]s
    /// at generate and fail pointedly on a missing tool (a `dotnet`/SDK
    /// absence surfaces here, not as an opaque child-spawn error mid-`zig
    /// build`). Opt-IN because rust/crystal steps predate the probe and the
    /// cross-generate `.os` seam can legitimately select a host-absent tool.
    /// Frozen fallback: csharp (`scripting_csharp.frozenProbeTools`). Default
    /// false → byte-identical (no probe).
    probe_tools: bool = false,
};

/// Parsed and validated `plugin.labelle` manifest.
///
/// Ownership: every string field (`name`, each `ConventionDir.name`
/// and `ConventionDir.extension`) is a heap allocation made by the
/// ZON parser via `parseString → toOwnedSlice`. Strings are deep
/// copies, *not* references into the source buffer — the source
/// buffer is freed immediately after parsing in `loadFromDir`.
/// Call `deinit` to release all heap allocations owned by the
/// manifest.
pub const PluginManifest = struct {
    name: []const u8,
    manifest_version: u8,
    convention_dirs: []const ConventionDir = &.{},

    /// Plugin-level assets (Asset-Plugins RFC Phase 2, labelle-assembler#576).
    /// Same `ResourceDef` shape as `project.labelle` / `pack.labelle`. Paths
    /// are relative to the plugin root (e.g. `assets/ui.json`). The assembler
    /// merges these into the game resource list namespaced `<plugin>__<name>`,
    /// copied+repathed into `packs/<plugin>/…` — exactly like a pack's
    /// `.resources` (Phase 1). Empty/absent = a code-only plugin (every plugin
    /// before this ticket) → byte-identical output.
    resources: []const config.ResourceDef = &.{},

    /// Names of packs BUNDLED inside this plugin at `<plugin>/packs/<name>/`
    /// (Asset-Plugins RFC Phase 2, labelle-assembler#576). Each nested pack has
    /// the identical structure to a game-local pack (its own `pack.labelle` +
    /// convention dirs) and registers through the SAME pack machinery — copy,
    /// scan, `pack__` namespacing, resource merge — as if declared directly in
    /// `project.labelle`. Empty/absent = a plugin that bundles no packs.
    packs: []const []const u8 = &.{},

    /// Game (or other unit) atlases this plugin's own `.resources`/prefabs
    /// deliberately draw from (Asset-Plugins RFC Phase 2). Same contract as a
    /// pack's `depends_on_resources`: every entry must resolve in the merged
    /// resource list. Empty/absent = self-contained.
    depends_on_resources: []const []const u8 = &.{},

    /// Script language this plugin's shipped scripts are written in
    /// (RFC-LANGUAGE-PLUGINS revs 8–9, assembler#584) — symmetric with
    /// `depends_on_resources`. Validated at load against
    /// `language_policy.SUPPORTED_LANGUAGES`, and at attach against the
    /// project's declared `.params.language` (a Lua-scripted plugin fails
    /// loudly in a Rust project, naming both sides). Absent = the plugin
    /// ships no language scripts (every plugin before this ticket) →
    /// byte-identical.
    requires_language: ?[]const u8 = null,

    /// Schema of the params this plugin accepts on its project.labelle
    /// `.plugins` entry (`.params = .{ … }`) — labelle-assembler#591.
    /// Declared under the `.params_schema` manifest key (NOT `.params`: on
    /// the plugin side that spelling would read as the plugin *setting*
    /// values; this is the schema the project's values are validated
    /// against). Parsed by a dedicated strict walk
    /// (`plugin_params.parseSchemaFromManifestSource`) — unknown keys inside
    /// a schema entry hard-fail even though the manifest-wide parse ignores
    /// unknown fields, so a typo'd `.requird` can't silently relax a
    /// contract. Empty = the plugin takes no schema-declared params (every
    /// plugin before #591; the native `language` fast path still applies) →
    /// byte-identical output.
    params_schema: []const plugin_params.ParamSchema = &.{},

    /// SPDX-style license identifier for a shipped/sold plugin (Asset-Plugins
    /// RFC Phase 2, labelle-cli#300). Surfaced by `labelle plugins`. Optional.
    license: ?[]const u8 = null,

    /// Author/vendor of the plugin (Asset-Plugins RFC Phase 2). Surfaced by
    /// `labelle plugins`. Optional.
    author: ?[]const u8 = null,

    /// Per-language capability rows (RFC-LANGUAGE-PLUGINS rev 17 §7,
    /// labelle-engine#619/#774). The assembler reads these generically for
    /// the declare phase: a row with a `.declare` capability names the tool
    /// to build + run over the language's declaration files. Empty/absent =
    /// the plugin declares no `.languages` (every plugin before rev 17, and
    /// languages still on the assembler's hardcoded runner table) →
    /// byte-identical output.
    languages: []const LanguageRow = &.{},

    /// Foreign plugin/engine events this plugin CONSUMES from inside its own
    /// module source (labelle-assembler#633) — e.g.
    /// `.consumes_events = .{ "pathfinding.path_found" }`. The consumption
    /// filter (#630) excludes dependency sources from its consumer scan (a
    /// plugin's own source names its tags at every emit site), so
    /// plugin-to-plugin consumption living in module source is invisible to
    /// it; declaring the events here force-keeps them in the generated
    /// `PluginEvents` union. Entries use the dotted
    /// (`<plugin>.<event>`) or qualified (`<plugin>__<event>`) spelling —
    /// the same two forms the scanner's needles match — and are resolved
    /// against the discovered event list at generate
    /// (`scan.resolveDeclaredConsume`; an unmatched entry fails generation
    /// loudly). Empty/absent = the plugin consumes nothing cross-plugin from
    /// module source (every plugin before #633) → byte-identical output.
    consumes_events: []const []const u8 = &.{},

    /// Assembler-provided build options this plugin's `build.zig` declares
    /// (assembler#776) — e.g. `.build_options = .{ "ios_sdk_path" }`. The
    /// generated build.zig passes such an option to this plugin's
    /// `b.dependency(...)` ONLY when it is listed here (or, for back-compat,
    /// when the plugin's `build.zig` visibly declares it — see
    /// `plugin_build_options.zig`): Zig rejects an undeclared `-D` option, so
    /// passing it to every plugin broke any plugin that does not take it.
    /// Validated at load against `plugin_build_options.provided` (a typo must
    /// not silently drop the option). Empty/absent = the plugin takes none
    /// → byte-identical output.
    build_options: []const []const u8 = &.{},

    /// Allocator that owns the parsed strings and slice. Stored on
    /// the manifest so the caller doesn't have to remember to pass
    /// the right allocator to deinit.
    allocator: std.mem.Allocator,

    /// The `.languages` row for `language`, or null. The declare phase reads
    /// `row.declare` to drive the generic invocation contract.
    pub fn languageRow(self: *const PluginManifest, language: []const u8) ?LanguageRow {
        for (self.languages) |row| {
            if (std.mem.eql(u8, row.name, language)) return row;
        }
        return null;
    }

    pub fn deinit(self: *PluginManifest) void {
        // Free every heap-allocated field individually.
        // zon_owned.free walks slices and structs recursively,
        // so passing `self.convention_dirs` frees each element's
        // nested `name` and `extension` strings in addition to the
        // outer slice.
        zon_owned.free(self.allocator, self.name);
        zon_owned.free(self.allocator, self.convention_dirs);
        zon_owned.free(self.allocator, self.resources);
        zon_owned.free(self.allocator, self.packs);
        zon_owned.free(self.allocator, self.depends_on_resources);
        zon_owned.free(self.allocator, self.requires_language);
        zon_owned.free(self.allocator, self.license);
        zon_owned.free(self.allocator, self.author);
        zon_owned.free(self.allocator, self.languages);
        zon_owned.free(self.allocator, self.consumes_events);
        zon_owned.free(self.allocator, self.build_options);
        // Not parser-allocated (the strict schema walk owns its copies) but
        // shape-compatible; freed through its own helper for symmetry.
        plugin_params.freeSchema(self.allocator, self.params_schema);
    }
};

// ── Errors ─────────────────────────────────────────────────────────
//
// loadOptional uses an inferred error set so it composes cleanly with
// std.fs and std.zon error unions across Zig versions. The manifest-
// specific validation errors the caller might want to match on are:
//
//   error.PluginManifestParseError         — ZON parser rejected the file
//   error.PluginManifestNameMismatch       — plugin.labelle name != .plugins entry name
//   error.PluginManifestReservedDirName    — plugin tried to claim a reserved name
//   error.PluginManifestUnsafeDirName      — convention_dir name is not a safe relative segment
//   error.PluginManifestMissingExtension   — copy_and_scan entry omitted its required extension
//   error.PluginManifestUnknownVersion     — manifest_version is < 1 or > what we support
//   error.PluginManifestUnknownLanguage    — requires_language names a language outside
//                                             language_policy.SUPPORTED_LANGUAGES (#584)
//   error.PluginManifestUnknownBuildOption — a `.build_options` entry names an
//                                             option the assembler does not supply (#776)
//   error.PluginManifestInvalidParamsSchema — a `.params_schema` entry breaks the shape
//                                             rules (unknown key, missing name/type,
//                                             enum⇔values pairing, default/type mismatch,
//                                             required×default, non-identifier names) (#591)
//
// The pack-manifest path (`loadPackFromDir`) additionally raises:
//   error.PackAndPluginManifestConflict    — a pack.labelle dir ALSO ships
//                                             decl-module content (mutually exclusive)

/// Read and parse `plugin.labelle` for the given plugin if it exists.
///
/// Returns `null` when the plugin has no manifest file (legal — many
/// plugins like labelle-pathfinder don't need one). Returns a parsed
/// `PluginManifest` on success. Errors on parse failure, name
/// mismatch, reserved-name collision, or an unsupported manifest_version.
///
/// The returned manifest's strings are backed by `raw` inside the
/// struct — call `deinit` to release them.
pub fn loadOptional(
    allocator: std.mem.Allocator,
    plugin: config.PluginDep,
    project_dir: []const u8,
) !?PluginManifest {
    const plugin_dir = try cache.resolvePlugin(allocator, plugin, project_dir);
    defer allocator.free(plugin_dir);
    return loadFromDir(allocator, plugin_dir, plugin.name);
}

/// Lower-level entry point: read and parse `plugin.labelle` from a
/// known plugin directory. The caller already resolved the plugin
/// name to a path (for example via `cache.resolvePlugin`).
///
/// `expected_name` is what `project.labelle`'s `.plugins` entry calls
/// the plugin — the manifest's `name` field must match.
///
/// Returns `null` if the plugin has no `plugin.labelle` (legal — many
/// plugins like labelle-pathfinder don't need one). Errors on:
///   - ZON parse failure                  → PluginManifestParseError
///   - name mismatch                      → PluginManifestNameMismatch
///   - unsupported manifest_version       → PluginManifestUnknownVersion
///   - reserved convention_dir name       → PluginManifestReservedDirName
///   - unsafe convention_dir name         → PluginManifestUnsafeDirName
///   - missing extension on copy_and_scan → PluginManifestMissingExtension
///
/// The returned manifest owns its strings as deep heap copies made by
/// the ZON parser; the source buffer is freed before returning. Call
/// `PluginManifest.deinit` to release them.
///
/// Exposed publicly so tests and tooling can exercise the manifest
/// machinery without needing the full plugin-cache resolution path.
pub fn loadFromDir(
    allocator: std.mem.Allocator,
    plugin_dir: []const u8,
    expected_name: []const u8,
) !?PluginManifest {
    const manifest_path = try std.fs.path.join(allocator, &.{ plugin_dir, "plugin.labelle" });
    defer allocator.free(manifest_path);

    // Read the file. If the file does not exist, return null — this is
    // a legal "no manifest" plugin (e.g. labelle-pathfinder).
    const cwd = std.Io.Dir.cwd();
    const raw_bytes = cwd.readFileAlloc(config.globalIo(), manifest_path, allocator, .limited(64 * 1024)) catch |err| {
        if (err == error.FileNotFound) return null;
        return err;
    };
    defer allocator.free(raw_bytes);

    // ZON parser needs a sentinel-terminated buffer.
    const raw_z = try allocator.dupeSentinel(u8, raw_bytes, 0);
    defer allocator.free(raw_z);

    // Parse with the typed ZON struct (matches gui_resolve.zig pattern).
    // The parser allocates fresh string copies via parseString →
    // toOwnedSlice, so raw_z can be freed immediately after parsing
    // succeeds — the returned slices are independent heap allocations.
    //
    // ignore_unknown_fields = true is intentional forward-compat: a
    // manifest from a future plugin that adds a new optional field
    // should still load in an older CLI. Hard-incompat changes bump
    // manifest_version (checked below) rather than adding fields.
    const parsed = zon_owned.fromSliceAlloc(ZonManifest, allocator, raw_z, null, .{
        .ignore_unknown_fields = true,
    }) catch |err| {
        std.debug.print(
            "labelle: failed to parse plugin.labelle for plugin '{s}' at {s}\n  parser error: {any}\n  see docs/RFC-plugin-manifest.md for the manifest schema\n",
            .{ expected_name, manifest_path, err },
        );
        return error.PluginManifestParseError;
    };
    // From here on, validation may reject the manifest and we have to
    // free everything the parser allocated. zon.parse.free walks
    // structs recursively, so passing the whole `parsed` value frees
    // every nested string and slice.
    errdefer zon_owned.free(allocator, parsed);

    // ── Validate name matches the project's plugin declaration ──
    if (!std.mem.eql(u8, parsed.name, expected_name)) {
        std.debug.print(
            "labelle: plugin.labelle name mismatch\n  project.labelle declares plugin '{s}'\n  but its plugin.labelle has name = '{s}'\n  at {s}\n",
            .{ expected_name, parsed.name, manifest_path },
        );
        return error.PluginManifestNameMismatch;
    }

    // ── Validate manifest_version ──
    // Valid versions: 1 <= v <= SUPPORTED_MANIFEST_VERSION. Version 0 is
    // not a real schema version — probably a plugin author who forgot to
    // set the field or typed 0 by accident — and should be flagged the
    // same way as an unknown future version.
    if (parsed.manifest_version < 1 or parsed.manifest_version > SUPPORTED_MANIFEST_VERSION) {
        std.debug.print(
            "labelle: plugin '{s}' has manifest_version {d}\n  but this labelle-assembler release supports manifest_version 1..{d}\n  fix the plugin.labelle manifest or upgrade/downgrade labelle-assembler\n",
            .{ expected_name, parsed.manifest_version, SUPPORTED_MANIFEST_VERSION },
        );
        return error.PluginManifestUnknownVersion;
    }

    // ── Validate every convention_dir entry ──
    for (parsed.convention_dirs) |dir| {
        // Reserved names — mustn't shadow a hardcoded convention dir.
        if (isReservedDirName(dir.name)) {
            std.debug.print(
                "labelle: plugin '{s}' tried to declare convention_dir '{s}'\n  but '{s}' is reserved for first-class engine concepts.\n  reserved names: ",
                .{ expected_name, dir.name, dir.name },
            );
            for (RESERVED_DIR_NAMES, 0..) |name, i| {
                if (i > 0) std.debug.print(", ", .{});
                std.debug.print("{s}", .{name});
            }
            std.debug.print("\n  pick a different directory name for this plugin.\n", .{});
            return error.PluginManifestReservedDirName;
        }

        // Path-traversal guard. `dir.name` is concatenated into a path
        // passed to copyAndScan / copyDirRecursive, so a malicious or
        // buggy plugin declaring "../../etc" or "/abs/path" could
        // read/write outside the game root. Require a plain relative
        // segment: non-empty, no path separators, no `..` or `.`,
        // no leading `/` or `\`, no null bytes.
        if (!isSafeDirName(dir.name)) {
            std.debug.print(
                "labelle: plugin '{s}' declared convention_dir name '{s}' that is not a safe relative directory name\n  directory names must be plain single segments (no '/', '\\', '..', '.', absolute paths, or NUL)\n",
                .{ expected_name, dir.name },
            );
            return error.PluginManifestUnsafeDirName;
        }

        // Scan modes require an explicit extension. root.zig used to
        // silently default to ".zig", which hid typos and surprised
        // plugin authors scanning .jsonc or .zon files. The RFC marks
        // extension as required for these modes — enforce it here at
        // load time with a clear diagnostic. `copy_only` skips scanning
        // entirely so extension is irrelevant and must stay null-or-anything.
        const needs_extension = dir.mode == .copy_and_scan or dir.mode == .ship_from_plugin;
        if (needs_extension and dir.extension == null) {
            std.debug.print(
                "labelle: plugin '{s}' declared convention_dir '{s}' with mode .{s}\n  but 'extension' is missing. scan modes require a file extension (e.g. \".zig\").\n  use mode .copy_only if you want to copy every file regardless of extension.\n",
                .{ expected_name, dir.name, @tagName(dir.mode) },
            );
            return error.PluginManifestMissingExtension;
        }
    }

    // ── Validate every nested `.packs` name (Phase 2, #576) ──
    // A nested pack name is concatenated into `<plugin>/packs/<name>/` and into
    // the target `packs/<name>/…`, so it must be a plain relative segment for
    // the same path-traversal reason `convention_dirs` names are guarded.
    for (parsed.packs) |pack_name| {
        if (!isSafeDirName(pack_name)) {
            std.debug.print(
                "labelle: plugin '{s}' declared nested pack name '{s}' that is not a safe relative directory name\n  pack names must be plain single segments (no '/', '\\', '..', '.', absolute paths, or NUL)\n",
                .{ expected_name, pack_name },
            );
            return error.PluginManifestUnsafeDirName;
        }
    }

    // ── Validate `requires_language` shape (#584, opened by #619) ──
    // Load-time validation is SHAPE-only now (a plain lowercase
    // identifier): the vocabulary is no longer closed — a language may be
    // declared by a `.languages` capability row in the scripting plugin's
    // manifest (RFC-LANGUAGE-PLUGINS §7), which THIS manifest cannot see.
    // The real vocabulary + MATCH checks run in the generate-time policy
    // gate (`language_policy.checkRequiresLanguage`, against frozen ∪ rows).
    if (parsed.requires_language) |req| {
        if (!language_policy.isLanguageIdentifier(req)) {
            std.debug.print(
                "labelle: plugin '{s}' declares requires_language \"{s}\"\n  which is not a plain lowercase language identifier ([a-z][a-z0-9_]*)\n  at {s}\n",
                .{ expected_name, req, manifest_path },
            );
            return error.PluginManifestUnknownLanguage;
        }
    }

    // ── Validate `.languages` capability rows (#619) ──
    // Structural floor every row must meet, checked at LOAD with the plugin
    // named (not a downstream compile/silent-elision failure — codex #643
    // P2). This is NOT the forward-compat "only the selected row validates
    // strictly" rule: that governs unknown capability KEYS (handled by the
    // manifest-wide `ignore_unknown_fields`); `.name` safety and a non-empty
    // `.extensions` are REQUIRED fields of the row shape itself.
    //   1. `.name` — a valid enum-literal language identifier: the generated
    //      build.zig emits `.language = .<name>`, so a Zig keyword (`error`)
    //      or a non-`[a-z][a-z0-9_]*` name would render invalid code.
    //   2. `.extensions` — non-empty: the shared-dir + plugin-event
    //      consumption scans find a language's sources BY EXTENSION, so an
    //      extensionless row would silently elide every source it declares.
    for (parsed.languages) |row| {
        if (!language_policy.isLanguageIdentifier(row.name)) {
            std.debug.print(
                "labelle: plugin '{s}' declares a `.languages` row named \"{s}\"\n" ++
                    "  which is not a valid language identifier ([a-z][a-z0-9_]*, and not a Zig keyword)\n" ++
                    "  — it would emit an invalid `.language = .{s}` in the generated build.\n  at {s}\n",
                .{ expected_name, row.name, row.name, manifest_path },
            );
            return error.PluginManifestInvalidLanguageRow;
        }
        if (row.extensions.len == 0) {
            std.debug.print(
                "labelle: plugin '{s}' declares a `.languages` row for \"{s}\" with no `.extensions`\n" ++
                    "  — the assembler finds a language's sources by extension, so an extensionless\n" ++
                    "  row would silently ignore every file it declares. Add at least one, e.g. .extensions = .{{ \".{s}\" }}.\n  at {s}\n",
                .{ expected_name, row.name, row.name, manifest_path },
            );
            return error.PluginManifestInvalidLanguageRow;
        }
    }

    // ── Validate `.build_options` (#776) ──
    // Each entry names an option the ASSEMBLER supplies to the plugin's
    // `b.dependency(...)`. The vocabulary is closed: an unknown name is a
    // typo (or an option this assembler cannot supply), and ignoring it
    // would silently leave the plugin without the option it asked for.
    for (parsed.build_options) |opt| {
        if (!plugin_build_options.isProvided(opt)) {
            std.debug.print(
                "labelle: plugin '{s}' declares `.build_options` entry \"{s}\"\n" ++
                    "  but the assembler supplies only: {s}\n  at {s}\n",
                .{ expected_name, opt, plugin_build_options.provided_list, manifest_path },
            );
            return error.PluginManifestUnknownBuildOption;
        }
    }

    // ── Parse + validate `.params_schema` (#591) ──
    // A dedicated STRICT walk over the raw source: the typed parse above
    // deliberately ignores the key (manifest-wide forward compat — an older
    // assembler still loads a schema-bearing manifest), while inside a
    // schema entry unknown keys hard-fail with the plugin named. Shape rules
    // (identifier names, enum⇔values pairing, default/type agreement,
    // required×default) reject HERE, at manifest load, so a broken schema
    // never reaches generate-time validation.
    const params_schema = try plugin_params.parseSchemaFromManifestSource(allocator, raw_z, expected_name);
    errdefer plugin_params.freeSchema(allocator, params_schema);

    return PluginManifest{
        .name = parsed.name,
        .manifest_version = parsed.manifest_version,
        .convention_dirs = parsed.convention_dirs,
        .resources = parsed.resources,
        .packs = parsed.packs,
        .depends_on_resources = parsed.depends_on_resources,
        .requires_language = parsed.requires_language,
        .params_schema = params_schema,
        .license = parsed.license,
        .author = parsed.author,
        .languages = parsed.languages,
        .consumes_events = parsed.consumes_events,
        .build_options = parsed.build_options,
        .allocator = allocator,
    };
}

// ── ZON-parseable manifest type ───────────────────────────────────
//
// Mirrors the public-facing PluginManifest but without the lifetime
// fields, since the parser only knows about ZON-shaped data.
const ZonManifest = struct {
    name: []const u8,
    manifest_version: u8,
    convention_dirs: []const ConventionDir = &.{},
    // Asset-Plugins Phase 2 (#576 / cli#300). All optional/additive; an older
    // manifest that omits them parses to the byte-identical empty/null defaults.
    resources: []const config.ResourceDef = &.{},
    packs: []const []const u8 = &.{},
    depends_on_resources: []const []const u8 = &.{},
    license: ?[]const u8 = null,
    author: ?[]const u8 = null,
    // Language plugins P1 (#584). Optional/additive — absent parses to the
    // byte-identical null default.
    requires_language: ?[]const u8 = null,
    // Language plugins rev 17 (#619/#774). Optional/additive — absent parses
    // to the byte-identical empty default. Unknown row keys (a future
    // `.transpile`) ride the manifest-wide `ignore_unknown_fields`.
    languages: []const LanguageRow = &.{},
    // Declared plugin-to-plugin event consumption (#633). Optional/additive —
    // absent parses to the byte-identical empty default.
    consumes_events: []const []const u8 = &.{},
    // Assembler-provided build options the plugin declares (#776).
    // Optional/additive — absent parses to the byte-identical empty default.
    build_options: []const []const u8 = &.{},
};

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "ZonManifest: parses minimal manifest with one convention dir" {
    const src =
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "state_machines",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqualStrings("fsm", parsed.name);
    try testing.expectEqual(@as(u8, 1), parsed.manifest_version);
    try testing.expectEqual(@as(usize, 1), parsed.convention_dirs.len);
    try testing.expectEqualStrings("state_machines", parsed.convention_dirs[0].name);
    try testing.expectEqualStrings(".zig", parsed.convention_dirs[0].extension.?);
    try testing.expectEqual(ConventionDirMode.copy_and_scan, parsed.convention_dirs[0].mode);
}

test "ZonManifest: parses copy_only mode without extension" {
    const src =
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "fsm_assets",
        \\            .mode = .copy_only,
        \\        },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(ConventionDirMode.copy_only, parsed.convention_dirs[0].mode);
    try testing.expect(parsed.convention_dirs[0].extension == null);
}

test "ZonManifest: parses manifest with no convention_dirs" {
    const src =
        \\.{
        \\    .name = "marker_only",
        \\    .manifest_version = 1,
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqualStrings("marker_only", parsed.name);
    try testing.expectEqual(@as(usize, 0), parsed.convention_dirs.len);
}

test "ZonManifest: parses a .languages row with runtime_output + probe_tools capabilities (#619, migrated from #644 csharp)" {
    // A native row that DECLARES the runtime-output-staging + toolchain-probe
    // capabilities — the row-driven replacement for #644's `language ==
    // "csharp"` decisions. A future runtime-loaded language ships exactly
    // this shape and stages with zero assembler changes.
    const src =
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "csharp", .extensions = .{".cs"}, .kind = .native,
        \\           .module_root = "Game.cs", .stage_subdir = "native-csharp/src/game",
        \\           .runtime_output = true, .probe_tools = true },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    const row = parsed.languages[0];
    try testing.expect(row.runtime_output);
    try testing.expect(row.probe_tools);
    // Absence defaults to false (byte-identical for every row-less language).
    try testing.expectEqual(LanguageKind.native, row.kind);
}

test "ZonManifest: a .languages row omitting runtime_output/probe_tools defaults them false (#619)" {
    const src =
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "lua", .extensions = .{".lua"}, .kind = .embedded },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expect(!parsed.languages[0].runtime_output);
    try testing.expect(!parsed.languages[0].probe_tools);
}

test "ZonManifest: parses a .languages row with a declare capability (rev 17)" {
    const src =
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "rust", .extensions = .{".rs"}, .kind = .native,
        \\           .module_root = "mod.rs", .stage_subdir = "native/src/game",
        \\           .declare = .{ .tool = "labelle-declare-rs", .dir = "tools/declare-rs", .events = true } },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(@as(usize, 1), parsed.languages.len);
    const row = parsed.languages[0];
    try testing.expectEqualStrings("rust", row.name);
    try testing.expectEqual(LanguageKind.native, row.kind);
    try testing.expectEqual(@as(usize, 1), row.extensions.len);
    // A1 (rev 19): `.extensions` is authored dot-spelled.
    try testing.expectEqualStrings(".rs", row.extensions[0]);
    try testing.expectEqualStrings("mod.rs", row.module_root.?);
    // B1 (rev 19): the native staging subdir rides the row.
    try testing.expectEqualStrings("native/src/game", row.stage_subdir.?);
    try testing.expect(row.declare != null);
    try testing.expectEqualStrings("labelle-declare-rs", row.declare.?.tool);
    try testing.expectEqualStrings("tools/declare-rs", row.declare.?.dir);
    try testing.expect(row.declare.?.events);
}

test "ZonManifest: a .languages row tolerates unknown keys under ignore_unknown_fields (forward-compat)" {
    // A future row key must not break a bystander assembler: the
    // manifest-wide `ignore_unknown_fields` (loadFromDir's parse mode) must
    // reach nested rows too. Uses a genuinely-unknown capability key (a
    // stand-in for the NEXT one after `.transpile`) so the test keeps
    // proving forward-compat even now that `.transpile` is a KNOWN field. A
    // `.declare`-less row (an embedded language not yet on this table)
    // parses to a null capability.
    const src =
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "typescript", .extensions = .{"ts"}, .kind = .embedded,
        \\           .some_future_capability = .{ .foo = "bar" },
        \\           .declare = .{ .tool = "labelle-declare-ts", .dir = "tools/declare-ts", .events = true } },
        \\        .{ .name = "lua", .extensions = .{"lua"}, .kind = .embedded },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(
        ZonManifest,
        testing.allocator,
        src_z,
        null,
        .{ .ignore_unknown_fields = true },
    );
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(@as(usize, 2), parsed.languages.len);
    try testing.expectEqualStrings("labelle-declare-ts", parsed.languages[0].declare.?.tool);
    // The `.declare`-less lua row → null capability, no events.
    try testing.expect(parsed.languages[1].declare == null);
    try testing.expect(parsed.languages[1].module_root == null);
}

test "ZonManifest: parses a typescript .transpile capability with per-platform pins (rev 18)" {
    // The rev-18 transpile fetch-pin: a `.transpile` capability carrying the
    // exact version, the fetch-url template, and one `.platforms` pin per
    // host tuple (each with a mandatory `.sha512`). A `.declare`-less row —
    // typescript declares nothing today — parses to a null declare
    // capability beside a present transpile capability.
    const src =
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "typescript", .extensions = .{"ts"}, .kind = .embedded,
        \\           .transpile = .{
        \\               .emits = "js", .toolchain = "tsc", .version = "7.0.2",
        \\               .fetch_url = "https://registry.npmjs.org/@typescript/typescript-{platform}/-/typescript-{platform}-{version}.tgz",
        \\               .platforms = .{
        \\                   .{ .os = "linux", .arch = "x86_64", .platform = "linux-x64", .binary = "lib/tsc", .sha512 = "AAAA==" },
        \\                   .{ .os = "windows", .arch = "x86_64", .platform = "win32-x64", .binary = "lib/tsc.exe", .sha512 = "BBBB==" },
        \\               },
        \\           } },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(
        ZonManifest,
        testing.allocator,
        src_z,
        null,
        .{ .ignore_unknown_fields = true },
    );
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(@as(usize, 1), parsed.languages.len);
    const row = parsed.languages[0];
    try testing.expectEqualStrings("typescript", row.name);
    try testing.expect(row.declare == null);
    const t = row.transpile orelse return error.TestExpectedTranspile;
    try testing.expectEqualStrings("js", t.emits);
    try testing.expectEqualStrings("tsc", t.toolchain);
    try testing.expectEqualStrings("7.0.2", t.version);
    try testing.expectEqual(@as(usize, 2), t.platforms.len);
    try testing.expectEqualStrings("linux-x64", t.platforms[0].platform);
    try testing.expectEqualStrings("lib/tsc", t.platforms[0].binary);
    try testing.expectEqualStrings("AAAA==", t.platforms[0].sha512.?);
    try testing.expectEqualStrings("lib/tsc.exe", t.platforms[1].binary);
}

test "ZonManifest: parses ship_from_plugin mode with extension" {
    const src =
        \\.{
        \\    .name = "pathfinder",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "scripts",
        \\            .extension = ".zig",
        \\            .mode = .ship_from_plugin,
        \\        },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    // Note: "scripts" *is* reserved for the hardcoded engine convention,
    // so at the load level this entry would hit the reserved-name guard.
    // The raw ZON parser only cares about the shape of the enum, though.
    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(ConventionDirMode.ship_from_plugin, parsed.convention_dirs[0].mode);
    try testing.expectEqualStrings(".zig", parsed.convention_dirs[0].extension.?);
}

test "loadFromDir: rejects ship_from_plugin without extension" {
    // Scan modes need an explicit extension so the plugin author can't
    // accidentally ship a mixed-extension directory that the scanner
    // silently treats as .zig-only. Same rule as copy_and_scan.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "pathfinder",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "pathfinder_scripts",
        \\            .mode = .ship_from_plugin,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "pathfinder");
    try testing.expectError(error.PluginManifestMissingExtension, result);
}

test "loadFromDir: parses ship_from_plugin mode end-to-end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "pathfinder",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "pathfinder_bridges",
        \\            .extension = ".zig",
        \\            .mode = .ship_from_plugin,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "pathfinder")).?;
    defer manifest.deinit();

    try testing.expectEqual(ConventionDirMode.ship_from_plugin, manifest.convention_dirs[0].mode);
    try testing.expectEqualStrings("pathfinder_bridges", manifest.convention_dirs[0].name);
    try testing.expectEqualStrings(".zig", manifest.convention_dirs[0].extension.?);
}

test "ZonManifest: parses manifest with multiple convention dirs (different extensions on same name)" {
    const src =
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{ .name = "state_machines", .extension = ".zig",  .mode = .copy_and_scan },
        \\        .{ .name = "state_machines", .extension = ".zon",  .mode = .copy_and_scan },
        \\    },
        \\}
    ;
    const src_z = try testing.allocator.dupeSentinel(u8, src, 0);
    defer testing.allocator.free(src_z);

    const parsed = try zon_owned.fromSliceAlloc(ZonManifest, testing.allocator, src_z, null, .{});
    defer zon_owned.free(testing.allocator, parsed);

    try testing.expectEqual(@as(usize, 2), parsed.convention_dirs.len);
    try testing.expectEqualStrings(".zig", parsed.convention_dirs[0].extension.?);
    try testing.expectEqualStrings(".zon", parsed.convention_dirs[1].extension.?);
}

// ── loadFromDir integration tests against a real (tmp) plugin dir ──

fn writeManifestFile(tmp_dir: std.Io.Dir, body: []const u8) !void {
    var f = try tmp_dir.createFile(testing.io, "plugin.labelle", .{});
    defer f.close(testing.io);
    try f.writeStreamingAll(testing.io, body);
}

test "loadFromDir: returns null when plugin.labelle is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = try loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expect(result == null);
}

test "loadFromDir: parses a valid manifest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "state_machines",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "fsm")).?;
    defer manifest.deinit();

    try testing.expectEqualStrings("fsm", manifest.name);
    try testing.expectEqual(@as(u8, 1), manifest.manifest_version);
    try testing.expectEqual(@as(usize, 1), manifest.convention_dirs.len);
    try testing.expectEqualStrings("state_machines", manifest.convention_dirs[0].name);
    try testing.expectEqualStrings(".zig", manifest.convention_dirs[0].extension.?);
    try testing.expectEqual(ConventionDirMode.copy_and_scan, manifest.convention_dirs[0].mode);
}

test "provider settings: plugin v2 keeps runtime declarations and leaves commands to CLI" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeManifestFile(tmp.dir,
        \\.{ .name = "fixture", .manifest_version = 2,
        \\   .command_contract = ">=1.0.0 <2.0.0", .namespace = "probe",
        \\   .commands = .{ .{ .name = "inspect", .build_step = "tool", .executable = "bin/tool", .help = "Inspect" } },
        \\   .convention_dirs = .{ .{ .name = "custom_data", .mode = .copy_only } },
        \\}
    );
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var loaded = (try loadFromDir(testing.allocator, dir, "fixture")).?;
    defer loaded.deinit();
    try testing.expectEqual(@as(u8, 2), loaded.manifest_version);
    try testing.expectEqualStrings("custom_data", loaded.convention_dirs[0].name);
    try testing.expectEqual(@as(u8, 1), common.SUPPORTED_MANIFEST_VERSION);
}

test "provider settings: plugin v2 manifests with CLI hooks and targets still load (labelle-cli#406 phase 3a)" {
    // labelle-cli RFC #406 phase 3a adds two CLI-only record shapes to
    // plugin.labelle: `.hooks` (lifecycle hook records with enum-literal
    // `.step`/`.when` and a nested `.after_hooks` tuple) and `.targets` (a
    // tuple of strings). The assembler never reads either; both must ride
    // the manifest-wide `ignore_unknown_fields` parse in loadFromDir with
    // no schema change, leaving the runtime declarations intact.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeManifestFile(tmp.dir,
        \\.{ .name = "fixture", .manifest_version = 2,
        \\   .command_contract = ">=1.0.0 <2.0.0", .namespace = "probe",
        \\   .commands = .{ .{ .name = "inspect", .build_step = "tool", .executable = "bin/tool", .help = "Inspect" } },
        \\   .hooks = .{ .{ .id = "bundle", .step = .bundle, .target = "probe-target", .when = .replace, .build_step = "hook", .executable = "bin/hook", .after_hooks = .{} } },
        \\   .targets = .{ "probe-target" },
        \\   .convention_dirs = .{ .{ .name = "custom_data", .mode = .copy_only } },
        \\}
    );
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var loaded = (try loadFromDir(testing.allocator, dir, "fixture")).?;
    defer loaded.deinit();
    try testing.expectEqual(@as(u8, 2), loaded.manifest_version);
    try testing.expectEqualStrings("fixture", loaded.name);
    try testing.expectEqual(@as(usize, 1), loaded.convention_dirs.len);
    try testing.expectEqualStrings("custom_data", loaded.convention_dirs[0].name);
    try testing.expectEqual(ConventionDirMode.copy_only, loaded.convention_dirs[0].mode);
    // The ignore-unknown mechanism must not have widened the schema: the
    // parsed manifest carries no hooks/targets declarations.
    try testing.expect(!@hasField(ZonManifest, "hooks"));
    try testing.expect(!@hasField(ZonManifest, "targets"));
}

test "loadFromDir: errors on name mismatch" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "different_name");
    try testing.expectError(error.PluginManifestNameMismatch, result);
}

test "loadFromDir: errors on manifest_version higher than supported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 99,
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestUnknownVersion, result);
}

test "loadFromDir: errors on manifest_version zero" {
    // manifest_version = 0 is not a real schema version — catch the
    // "plugin author forgot to set it / typed 0 by accident" case with
    // the same error as an unknown future version.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 0,
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestUnknownVersion, result);
}

test "loadFromDir: errors when plugin tries to declare a reserved name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "components",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestReservedDirName, result);
}

test "loadFromDir: errors when plugin tries to declare the packs reserved name" {
    // `packs` is reserved for the pack-scan layout (#439) — a plugin must not
    // claim it and write into `<target>/packs/`, colliding with scanned packs.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "packs",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestReservedDirName, result);
}

test "loadFromDir: errors on malformed ZON" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm"
        \\    .manifest_version = 1   // missing comma above
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestParseError, result);
}

test "loadFromDir: parses copy_only mode end-to-end" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "fsm_extras",
        \\            .mode = .copy_only,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "fsm")).?;
    defer manifest.deinit();

    try testing.expectEqual(ConventionDirMode.copy_only, manifest.convention_dirs[0].mode);
    try testing.expectEqualStrings("fsm_extras", manifest.convention_dirs[0].name);
}

test "loadFromDir: rejects path traversal in convention_dir name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "evil",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "../../etc",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "evil");
    try testing.expectError(error.PluginManifestUnsafeDirName, result);
}

test "loadFromDir: rejects absolute path in convention_dir name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "evil",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "/tmp/absolute",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "evil");
    try testing.expectError(error.PluginManifestUnsafeDirName, result);
}

test "loadFromDir: rejects copy_and_scan without extension" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "state_machines",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "fsm");
    try testing.expectError(error.PluginManifestMissingExtension, result);
}

test "loadFromDir: parses Phase-2 .resources/.packs/depends_on_resources/license/author (#576)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Asset-Plugins Phase 2: a full plugin declares its OWN atlases, bundles
    // nested packs, overlays game atlases, and carries provenance metadata.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "dungeon_kit",
        \\    .manifest_version = 1,
        \\    .license = "MIT",
        \\    .author = "acme",
        \\    .resources = .{
        \\        .{ .name = "ui", .json = "assets/ui.json", .texture = "assets/ui.png" },
        \\    },
        \\    .packs = .{ "dungeon", "props" },
        \\    .depends_on_resources = .{ "characters" },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "dungeon_kit")).?;
    defer manifest.deinit();

    try testing.expectEqual(@as(usize, 1), manifest.resources.len);
    try testing.expectEqualStrings("ui", manifest.resources[0].name);
    try testing.expectEqualStrings("assets/ui.json", manifest.resources[0].json);
    try testing.expectEqual(@as(usize, 2), manifest.packs.len);
    try testing.expectEqualStrings("dungeon", manifest.packs[0]);
    try testing.expectEqualStrings("props", manifest.packs[1]);
    try testing.expectEqual(@as(usize, 1), manifest.depends_on_resources.len);
    try testing.expectEqualStrings("characters", manifest.depends_on_resources[0]);
    try testing.expectEqualStrings("MIT", manifest.license.?);
    try testing.expectEqualStrings("acme", manifest.author.?);
}

test "loadFromDir: Phase-2 fields absent → empty/null (byte-identity default)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{ .name = "code_only", .manifest_version = 1 }
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "code_only")).?;
    defer manifest.deinit();

    try testing.expectEqual(@as(usize, 0), manifest.resources.len);
    try testing.expectEqual(@as(usize, 0), manifest.packs.len);
    try testing.expectEqual(@as(usize, 0), manifest.depends_on_resources.len);
    try testing.expect(manifest.license == null);
    try testing.expect(manifest.author == null);
    try testing.expect(manifest.requires_language == null); // #584
    try testing.expectEqual(@as(usize, 0), manifest.consumes_events.len); // #633
}

test "loadFromDir: parses .consumes_events (#633)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A plugin declaring the foreign events its own module source consumes
    // — dotted and qualified spellings both legal (resolution against the
    // discovered event list happens at generate, in
    // `scan.resolveDeclaredConsume`).
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "walker",
        \\    .manifest_version = 1,
        \\    .consumes_events = .{
        \\        "pathfinding.path_found",
        \\        "box2d__collision_begin",
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "walker")).?;
    defer manifest.deinit();

    try testing.expectEqual(@as(usize, 2), manifest.consumes_events.len);
    try testing.expectEqualStrings("pathfinding.path_found", manifest.consumes_events[0]);
    try testing.expectEqualStrings("box2d__collision_begin", manifest.consumes_events[1]);
}

test "loadFromDir: a .languages row named after a Zig keyword is rejected at load (#619/#643 P2)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `error` is a valid `[a-z]+` shape but a Zig keyword — the generated
    // `.language = .error` would be a syntax error, so reject at load with
    // the plugin named, not as a downstream compile failure.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "error", .extensions = .{".err"}, .kind = .embedded },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try testing.expectError(
        error.PluginManifestInvalidLanguageRow,
        loadFromDir(testing.allocator, tmp_path, "scripting"),
    );
}

test "loadFromDir: a .languages row with no .extensions is rejected at load (#619/#643 P2)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // An extensionless row would silently elide every source it declares
    // (the scans find sources by extension) — reject at load with a pointed
    // diagnostic.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "ruby", .kind = .embedded },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    try testing.expectError(
        error.PluginManifestInvalidLanguageRow,
        loadFromDir(testing.allocator, tmp_path, "scripting"),
    );
}

test "loadFromDir: a well-formed .languages row (safe name + extensions) loads (#619)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "scripting",
        \\    .manifest_version = 1,
        \\    .languages = .{
        \\        .{ .name = "zephyr", .extensions = .{".zy"}, .kind = .embedded },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "scripting")).?;
    defer manifest.deinit();
    try testing.expectEqual(@as(usize, 1), manifest.languages.len);
    try testing.expectEqualStrings("zephyr", manifest.languages[0].name);
    try testing.expectEqualStrings(".zy", manifest.languages[0].extensions[0]);
}

test "loadFromDir: parses requires_language (#584)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A plugin whose shipped scripts are Lua declares the requirement
    // (symmetric with depends_on_resources); the attach-time match against
    // the project's `.params.language` runs in the generate gate.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "lua_toolkit",
        \\    .manifest_version = 1,
        \\    .requires_language = "lua",
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "lua_toolkit")).?;
    defer manifest.deinit();

    try testing.expectEqualStrings("lua", manifest.requires_language.?);
}

test "loadFromDir: rejects a shape-invalid requires_language; identifier-shaped unknowns load (#584, opened by #619)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Not a lowercase identifier → rejected at load with the manifest named.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "lua_toolkit",
        \\    .manifest_version = 1,
        \\    .requires_language = "Not-A-Language",
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "lua_toolkit");
    try testing.expectError(error.PluginManifestUnknownLanguage, result);

    // "cobol" is identifier-shaped: the vocabulary is OPEN now (#619 — a
    // language may be declared by a scripting-plugin `.languages` row this
    // manifest cannot see), so it LOADS; the generate-time policy gate
    // (`checkRequiresLanguage` against frozen ∪ rows) owns the rejection.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "lua_toolkit",
        \\    .manifest_version = 1,
        \\    .requires_language = "cobol",
        \\}
    );
    var manifest = (try loadFromDir(testing.allocator, tmp_path, "lua_toolkit")).?;
    defer manifest.deinit();
    try testing.expectEqualStrings("cobol", manifest.requires_language.?);
}

test "loadFromDir: rejects a nested pack name that escapes the plugin dir (#576)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A `.packs` entry is joined into `<plugin>/packs/<name>/` — a traversal
    // segment would let a plugin reach outside its own tree.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "evil",
        \\    .manifest_version = 1,
        \\    .packs = .{ "../../etc" },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    const result = loadFromDir(testing.allocator, tmp_path, "evil");
    try testing.expectError(error.PluginManifestUnsafeDirName, result);
}

test "loadFromDir: ignore_unknown_fields allows forward-compat manifests" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A future v1-compatible manifest that adds a hypothetical `author`
    // field. An older CLI should silently ignore the unknown field and
    // still load the rest of the manifest.
    try writeManifestFile(tmp.dir,
        \\.{
        \\    .name = "fsm",
        \\    .manifest_version = 1,
        \\    .author = "future-you",
        \\    .convention_dirs = .{
        \\        .{
        \\            .name = "state_machines",
        \\            .extension = ".zig",
        \\            .mode = .copy_and_scan,
        \\        },
        \\    },
        \\}
    );

    const tmp_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(tmp_path);

    var manifest = (try loadFromDir(testing.allocator, tmp_path, "fsm")).?;
    defer manifest.deinit();

    try testing.expectEqualStrings("fsm", manifest.name);
    try testing.expectEqual(@as(usize, 1), manifest.convention_dirs.len);
}
