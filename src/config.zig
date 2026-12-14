/// Type definitions for the labelle-cli generator.
/// Pure types — no template or I/O dependencies.
const std = @import("std");
const zon_owned = @import("zon_owned.zig");
const builtin = @import("builtin");

/// Process-wide Io handle used by helpers in cache.zig / scanner.zig / etc.
/// that historically used `std.fs.cwd()` (which no longer exists on 0.16).
/// Must be initialized from `main()` by calling `initGlobalIo()` with the
/// process Init block, so the underlying Threaded impl sees the real env.
///
/// Tests don't call `main`, so `globalIo()` lazy-initializes a default
/// Threaded instance with empty argv0 / environ on first access.
var _global_threaded: std.Io.Threaded = undefined;
var _global_io: std.Io = undefined;
var _global_environ: std.process.Environ = .empty;
var _global_io_initialized: bool = false;

/// Initialize the process-wide Io. Call once from main() before any helpers
/// access globalIo(). The provided minimal block is forwarded into a
/// Threaded instance whose lifetime is the rest of the process.
pub fn initGlobalIo(minimal: std.process.Init.Minimal) void {
    _global_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{
        .argv0 = .init(minimal.args),
        .environ = minimal.environ,
    });
    _global_io = _global_threaded.io();
    _global_environ = minimal.environ;
    _global_io_initialized = true;
}

pub fn globalIo() std.Io {
    if (!_global_io_initialized) {
        _global_threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
        _global_io = _global_threaded.io();
        _global_io_initialized = true;
    }
    return _global_io;
}

pub fn globalEnviron() std.process.Environ {
    if (builtin.is_test) return std.testing.environ;
    return _global_environ;
}

/// Interpret the `LABELLE_EDITOR_PREVIEW` env-var value (labelle-studio Play
/// mode). Documented spelling is `LABELLE_EDITOR_PREVIEW=1`; `true` is
/// accepted as a courtesy alias. Anything else — including `0`, `false`, and
/// the empty string — is OFF, so `LABELLE_EDITOR_PREVIEW=0` explicitly
/// disables preview even when a wrapper exported the var. Pure so the parsing
/// rule is unit-testable without touching the process environment.
/// Interpret the `LABELLE_WASM_THREADS` env-var value (labelle-web#24): the
/// same spelling rules as `LABELLE_EDITOR_PREVIEW` (`1`/`true` on, anything
/// else off).
pub fn wasmThreadsEnvEnabled(value: []const u8) bool {
    return editorPreviewEnvEnabled(value);
}

pub fn editorPreviewEnvEnabled(value: []const u8) bool {
    return std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
}

test "editorPreviewEnvEnabled: '1'/'true' enable; '0'/'false'/empty/garbage don't" {
    try std.testing.expect(editorPreviewEnvEnabled("1"));
    try std.testing.expect(editorPreviewEnvEnabled("true"));
    try std.testing.expect(!editorPreviewEnvEnabled("0"));
    try std.testing.expect(!editorPreviewEnvEnabled("false"));
    try std.testing.expect(!editorPreviewEnvEnabled(""));
    try std.testing.expect(!editorPreviewEnvEnabled("yes"));
    try std.testing.expect(!editorPreviewEnvEnabled("TRUE"));
}

/// Graphics / windowing backend selection. `null` is a headless backend
/// (no graphics context, no input, no audio, no window) that drives the
/// generated `main()` through a fixed-frame tick loop — used for
/// lifecycle / determinism / integration tests that don't exercise
/// rendering. Extracted out-of-tree — see the labelle-null package for the
/// no-op implementations (resolved via builtinProvider, #386 Phase 6c).
pub const Backend = enum { raylib, sokol, sdl, bgfx, wgpu, null };
pub const Platform = enum { desktop, ios, android, wasm };

/// A capability a backend provider may declare it supports (and a project may
/// require). This is the DECLARATIVE MIRROR of the `@hasDecl`-gated optional
/// backend decls (RFC "Opening the ecosystem — Capability negotiation",
/// §1645-1683): the optional decl is the *mechanism*, the capability flag is
/// the *advertisement* the resolver reads WITHOUT compiling the provider, so a
/// missing capability surfaces as an early project-level error instead of a
/// deep `@compileError` in generated `main.zig`.
///
/// The set is the RFC's core seven (§1656-1665) EXTENDED with the platform
/// capabilities the codegen already branches on (`cfg.platform`) and the
/// OGG-decode backend seam:
///   - `screenshots`         — `takeScreenshot()` (headless CI, preview).
///   - `compressed_textures` — ASTC/KTX2 GPU-native upload path.
///   - `fonts`               — `decodeFont` / `uploadFontAtlas`.
///   - `gamepad_polling`     — the input source provides gamepad state.
///   - `raw_gui_adapter`     — in-backend imgui adapter (not just the C++ bridge).
///   - `headless`            — can run with no window surface.
///   - `surface_loss`        — implements `surfaceLost` / `surfaceRestored` (mobile).
///   - `wasm` / `android` / `ios` — the provider supports building for that platform.
///   - `audio_ogg`           — the provider decodes OGG/Vorbis audio.
///
/// Shared by the manifest parser (`BackendManifest.capabilities`) and the
/// project-side requirement derivation (`capabilities.requiredCapabilities`),
/// so a declared capability and a required capability are the SAME nominal type
/// — no string matching, and adding a variant is caught by the exhaustiveness
/// checker on both sides.
pub const Capability = enum {
    screenshots,
    compressed_textures,
    fonts,
    gamepad_polling,
    raw_gui_adapter,
    headless,
    surface_loss,
    wasm,
    android,
    ios,
    audio_ogg,
};

/// Project logical Y-axis convention (RFC-Y-AXIS-CONVENTION, epic
/// labelle-engine#640). Parsed from `project.labelle`'s `.y_axis` key and
/// emitted onto the generated game's `engine.GameConfigWithYAxis(..., .up|.down)`
/// call (mirrors the engine `core.YAxis` enum).
///
/// - `.up`: `y = 0` at the BOTTOM, +Y goes up — the math-/platformer-natural
///   convention every labelle game shipped with before the convention split.
/// - `.down`: `y = 0` at the TOP, +Y goes down — the screen-native default
///   the framework moves to.
///
/// There is intentionally NO default here in `project.labelle`: an absent
/// `.y_axis` is a hard error during the transition release (the unset-guard),
/// so no existing game silently flips when the framework default becomes
/// `.down`. See `requireYAxis` and RFC §4 / the Migration section.
pub const YAxis = enum { up, down };
/// Who switches to the scene `labelle run --scene=<name>` asked for — see
/// `ProjectConfig.scene_override` (assembler#751).
pub const SceneOverride = enum { generated, project };

/// Texture container a platform ships atlases in. `.png` (source, CPU-decoded
/// at load) or `.astc` (GPU-native compressed, zero decode — see #340).
pub const AssetFormat = enum { png, astc };

/// ASTC block footprint an atlas is encoded at. Every block is a fixed 128
/// bits, so the footprint IS the bits-per-pixel dial: `8x8` = 2 bpp, `4x4`
/// = 8 bpp. Accepted per-resource so a detailed character/UI sheet can pay
/// for fidelity while a large flat room sheet stays cheap.
///
/// Mirrors labelle-cli's `astc.BlockSize` — the CLI owns the conversion and
/// is the only consumer; this enum exists so the strict `project.labelle`
/// parse accepts the field. Tag names are astcenc's block arguments.
pub const AstcBlockSize = enum {
    @"4x4",
    @"5x5",
    @"6x6",
    @"8x8",
    @"10x10",
    @"12x12",
};

/// Per-target `AssetFormat` selection. ASTC support is mandatory on
/// Android/iOS GLES/Metal and desktop GLES/Metal/Vulkan, but spotty on the web
/// (Safari yes, desktop browsers via extensions) — so the default is `.png`
/// everywhere and each target opts into `.astc` explicitly.
///
/// Keyed by TARGET name (labelle-cli RFC #471 P1). `project.labelle` may use
/// any identifier key: the keys below are the targets this assembler
/// generates for, and every other key is stripped before the strict typed
/// parse and ignored (`target_keys.stripUnknown`, warned once per `generate`).
/// `web` is the original spelling of the `wasm` key, kept indefinitely as a
/// warned alias (owner decision D9); `wasm` wins when both are set.
pub const AssetCompression = struct {
    desktop: AssetFormat = .png,
    android: AssetFormat = .png,
    ios: AssetFormat = .png,
    wasm: ?AssetFormat = null,
    /// Alias for `wasm`. Optional so an absent key is distinguishable from
    /// an explicit `.png`: an explicit `.wasm` always wins over it.
    web: ?AssetFormat = null,

    /// The selected format for `platform`.
    pub fn formatFor(self: AssetCompression, platform: Platform) AssetFormat {
        return switch (platform) {
            .desktop => self.desktop,
            .android => self.android,
            .ios => self.ios,
            .wasm => self.wasm orelse self.web orelse .png,
        };
    }
};

/// Desktop gamepad source selection (core#28 slice 5).
///
/// The DEFAULT when `.gamepad` is omitted is backend-aware — see
/// `ProjectConfig.effectiveGamepad()`: raylib/sokol default to `.auto`, bgfx
/// and wgpu default to `.none` (assembler#533; both are renderers with no
/// native gamepad input, so they should not pull SDL unless the project opts
/// in explicitly).
///
/// - `.auto`: the shared windowless-SDL desktop gamepad source
///   (`backends/sdl_gamepad/`) is staged, SDL2 is linked, and the raylib /
///   sokol / bgfx desktop backends route their gamepad queries through it — on
///   ALL desktop OSes including Linux.
/// - `.none`: opt out entirely. `sdl_gamepad` is NOT staged, SDL2 is NOT
///   linked, and both backends' desktop gamepad queries resolve to a
///   truly-disabled path (return false/0/empty). For raylib this means NO
///   GLFW-native fallback — gamepad input is off. No SDL anywhere in the
///   generated build.
///
/// NOTE: a Linux→udev native path (so `.auto` could avoid SDL on Linux) is
/// deferred; `.auto` keeps SDL on Linux for now.
pub const GamepadSource = enum { auto, none };
pub const EcsChoice = enum { mock, zig_ecs, zflecs, mr_ecs };

/// Plugin-event folding policy (labelle-assembler#630).
///
/// - `.consumed` (default): fold a discovered `<plugin>__<event>` variant
///   into the generated `PluginEvents` union only when something in the
///   project actually references it (see
///   `scan.filterConsumedEvents` — conservative text scan over game
///   sources, flows, and staged plugin/pack files). Unconsumed variants
///   are elided, flipping the plugins' comptime `@hasField(GameEvents,
///   tag)` emit gates to zero-cost-when-unused.
/// - `.all`: restore the unconditional pre-#630 folding — every
///   discovered event becomes a variant whether or not anything
///   subscribes. Escape hatch for projects that reference event tags in
///   ways the text scan cannot see (e.g. runtime-built strings).
pub const PluginEventsMode = enum { consumed, all };

/// CLI version — injected from root build.zig via build options.
pub const CLI_VERSION = @import("build_options").cli_version;

/// Library versions — from versions.zon, injected via build options.
/// These are the tested compatible versions for this CLI release.
pub const CORE_VERSION = @import("build_options").core_version;
pub const ENGINE_VERSION = @import("build_options").engine_version;
pub const GFX_VERSION = @import("build_options").gfx_version;

/// This assembler binary's own version — stamped into `assembler_version`
/// of a freshly scaffolded project.labelle by the `init` subcommand.
/// Release builds stamp the tag via build options; other builds use 0.0.0-dev.
pub const ASSEMBLER_VERSION = @import("build_options").assembler_version;

/// Bundled adapter sources belong to the assembler release, not the CLI.
/// Keep explicit release/local pins; unpinned projects use this binary's stamp.
pub fn assemblerPackageVersion(pin: ?[]const u8) []const u8 {
    return pin orelse ASSEMBLER_VERSION;
}

test "assembler package selection is independent of the CLI version" {
    const cfg = ProjectConfig{ .name = "clean-home", .labelle_version = "1.61.2" };
    try std.testing.expectEqualStrings(ASSEMBLER_VERSION, assemblerPackageVersion(cfg.assembler_version));
    try std.testing.expectEqualStrings("0.116.0", assemblerPackageVersion("0.116.0"));
    try std.testing.expectEqualStrings("local:../assembler", assemblerPackageVersion("local:../assembler"));
}

/// A plugin dependency declared in project.labelle.
/// Plugins are external packages with a repo URL and version tag.
/// Use `repo = "local:../../path"` for local development overrides.
pub const PluginDep = struct {
    name: []const u8,
    repo: []const u8 = "",
    version: []const u8 = "",
    /// Directory INSIDE the fetched `.repo` archive that holds the plugin
    /// (#771), for a plugin that lives in a monorepo rather than at the root
    /// of a repo of its own — e.g. the assembler's imgui debug overlay:
    ///
    ///     .{ .name = "debug", .repo = "github.com/labelle-toolkit/labelle-assembler",
    ///        .version = "0.118.0", .subdir = "plugins/debug" },
    ///
    /// The archive is still fetched and cached whole at
    /// `packages/plugins/<repo>/<version>`; only the plugin ROOT moves to
    /// `<that>/<subdir>`. Empty = the repo root (every entry before #771).
    /// Remote pins only: a `local:`/`@` repo already names the plugin
    /// directory itself. Validated by `cache/plugin_subdir.zig`.
    subdir: []const u8 = "",
    /// Game states this plugin runs in. Empty = all states (plugin default).
    /// Overrides the plugin's own `Systems.game_states` if set.
    states: []const []const u8 = &.{},

    /// Plugin-specific parameters — the generic `.params` bag (assembler#584
    /// design review). Plugin options deliberately do NOT become bespoke
    /// `PluginDep` fields; they ride this one nested literal:
    ///
    ///     .{ .name = "scripting", .repo = "github.com/labelle-toolkit/labelle-scripting",
    ///        .version = "…", .params = .{ .language = "lua" } },
    ///
    /// `Params` below is the v1 slice of the mechanism. `null` = the plugin
    /// takes no parameters (every entry before #584) → byte-identical default.
    params: ?Params = null,

    /// The GENERIC params bag (#591): every `.params` key/value pair as the
    /// project declared it, heterogeneously typed
    /// (`plugin_params.Param` — string/i64/f64/bool/enum-literal scalars).
    /// Populated by `plugin_params.parseProjectConfig`'s Zoir side-walk of
    /// the raw project.labelle (the STRICT typed parser cannot represent
    /// plugin-declared keys — see that module's doc), never by the typed ZON
    /// parse: treat it as assembler-internal, not authorable. Validated at
    /// generate time against the attached plugin's `.params_schema`
    /// (`plugin_params.validateAndResolve`). `null` = the entry declares no
    /// `.params` (byte-identical default). Shapes are
    /// `zon_owned.free`-compatible, so freeing a parsed `ProjectConfig`
    /// frees the bag with it.
    params_bag: ?[]const @import("plugin_params.zig").Param = null,

    /// The typed FAST-PATH slice of the params mechanism (#589): `language`
    /// is the one natively recognized param — a schema-less plugin (every
    /// published scripting pin predating #591's `.params_schema`) may set it
    /// and nothing else. Kept closed deliberately: an unknown key here is a
    /// hard parse error BY CONSTRUCTION for any caller on the plain typed
    /// parse (`ignore_unknown_fields = false`), so nothing silently drops if
    /// the tolerant `plugin_params.parseProjectConfig` path is bypassed.
    /// Schema-declared params (#591) ride `params_bag` above and SUPERSEDE
    /// this fast path the moment the plugin publishes a schema.
    pub const Params = struct {
        /// Script language this plugin provides (RFC-LANGUAGE-PLUGINS revs
        /// 8–9, epic labelle-engine#237, assembler#584). Set on the ONE
        /// scripting plugin entry (`labelle-scripting`):
        /// `.params = .{ .language = "lua" }`. Deliberately SINGULAR — one
        /// script language per project; mixing is unrepresentable in config.
        /// Validated at generate time (`language_policy`): the value must be
        /// a supported language and at most one `.plugins` entry may set it.
        /// Parse + validate only for now — no codegen consumes it yet (the
        /// scripting plugin that does lands separately).
        language: ?[]const u8 = null,
    };

    /// The entry's declared script language, whichever spelling carried it:
    /// the typed `.params.language` fast path (#589 — in-code literals and
    /// the closed typed parse) or a `language` entry in the generic
    /// `params_bag` (#591 — the tolerant parse extracts every `.params` key
    /// there), spelled EITHER as the legacy string (`.language = "lua"`) or
    /// as the enum literal (`.language = .lua`) a schema-declared enum param
    /// accepts. The single accessor `language_policy` and the scripting
    /// splice resolve through — and they run BEFORE param resolution, so a
    /// spelling missed here would silently skip the one-language checks and
    /// the whole splice (#591 review P2). When both the typed field and the
    /// bag are set (only possible on a hand-built config) the typed field
    /// wins; the parse path never populates both.
    pub fn declaredLanguage(self: PluginDep) ?[]const u8 {
        if (self.params) |p| {
            if (p.language) |lang| return lang;
        }
        if (self.params_bag) |bag| {
            for (bag) |param| {
                if (std.mem.eql(u8, param.name, "language")) {
                    return switch (param.value) {
                        .str, .enum_tag => |s| s,
                        else => null,
                    };
                }
            }
        }
        return null;
    }

    /// Returns true if this plugin uses a local path.
    /// Supports `local:../path` (relative to project) and `@libs/path` (inside project).
    pub fn isLocal(self: PluginDep) bool {
        return std.mem.startsWith(u8, self.repo, "local:") or
            std.mem.startsWith(u8, self.repo, "@");
    }

    /// Returns the local path portion of the repo string.
    /// `local:../foo` → `../foo`, `@libs/foo` → `libs/foo`.
    pub fn localPath(self: PluginDep) []const u8 {
        if (std.mem.startsWith(u8, self.repo, "local:"))
            return self.repo["local:".len..];
        if (std.mem.startsWith(u8, self.repo, "@"))
            return self.repo["@".len..];
        return self.repo;
    }
};

// ── iOS Configuration ──────────────────────────────────────────────

/// The project.labelle `.ios` block — DEPRECATED, and empty on purpose
/// (labelle-cli#471, item I4). The assembler's codegen never read it; its
/// former keys (`app_name`, `bundle_id`, `team_id`, `minimum_ios`,
/// `orientation`, `device_family`) configured the CLI's legacy iOS packaging,
/// which moved to the labelle-ios provider (`providers/ios.json`). A strict
/// parse that meets one fails with a "move it" hint (`ios_moved_keys.zig`);
/// `.ios = .{}` still parses so an emptied block is not an error.
pub const IosConfig = struct {};

// ── Android Configuration ──────────────────────────────────────────

/// RFC-I18N §8. `.default` is what the player sees at first launch;
/// `.reference` is which locale defines the canonical key set and is the
/// backfill source for gaps. They coincide for most games, which is why
/// `.reference` falls back to `.default` — they come apart when a studio
/// authors keys in English but ships Portuguese first.
pub const I18nConfig = struct {
    /// REQUIRED — the locale the game starts in. No implicit "en".
    default: []const u8,
    /// The locale keys are authored in. Defaults to `.default`.
    reference: ?[]const u8 = null,
    /// Promote coverage warnings (a used key missing from a locale) to build
    /// errors — the setting a release build turns on.
    strict: bool = false,
};

/// The project.labelle `.android` block: ONLY the keys the assembler's
/// codegen reads (labelle-cli#405, plan decision D4). Every APK-packaging key
/// (`package_name`, `app_name`, `min_sdk_version`, `orientation`,
/// `debuggable`, `version_name`, signing, …) lives in `providers/android.json`,
/// owned by the labelle-android provider; a strict parse that meets one fails
/// with a "move it" hint (`android_moved_keys.zig`).
pub const AndroidConfig = struct {
    /// Load resources from APK assets on acquisition (#763).
    /// Requires a packager that consumes apk_assets.json and deflates its files.
    /// Opt-in until labelle-android packaging supports that contract.
    load_assets_from_apk: bool = false,
    /// The NDK link level of the generated `build.zig`
    /// (`manifest_v2_splice/android.zig`). The provider reads its own
    /// `target_sdk_version` for the APK manifest.
    target_sdk_version: u32 = 34, // Android 14
    /// Launch the game fullscreen. The assembler emits a call to
    /// labelle-android's `immersive` service into the generated `main.zig`
    /// (`lifecycle/immersive.zig`; it needs the `android` plugin since
    /// labelle-engine#902); the labelle-android provider reads the same key
    /// for the fullscreen theme.
    immersive_mode: bool = false,
};

pub const LayerSpace = enum { world, screen, screen_fill };

pub const LayerDef = struct {
    name: []const u8,
    order: i8 = 0,
    space: LayerSpace = .world,
    /// Optional camera tag binding (Camera-Bound Layers RFC, engine#723/#724).
    /// When set, this layer's `gfx.LayerConfig` carries `.camera = "<tag>"`,
    /// binding the layer to the camera registered under that tag. `null` (the
    /// default) emits the pre-RFC `LayerConfig` literal byte-for-byte, so
    /// projects that author no binding see zero output drift. Validated at
    /// generate time: the tag must be ≤ 15 chars and a valid identifier
    /// (`[A-Za-z_][A-Za-z0-9_]*`).
    ///
    /// REQUIRES gfx ≥ 1.26.0 (the release that adds `LayerConfig.camera`). The
    /// assembler stays version-agnostic by design (RFC: "passes the tag through
    /// verbatim, no resolution at generate time"), so authoring `.camera` on an
    /// older gfx pin makes the generated `main.zig` fail to compile on that
    /// field. Opt-in: only projects that use the binding take on the floor.
    camera: ?[]const u8 = null,
};

/// Half-open codepoint range `[first, last)` baked into a font atlas.
/// Structurally identical to `labelle-gfx`'s `CodepointRange` and
/// `labelle-engine`'s `font_types.CodepointEntry` source range — the
/// assembler copies field-by-field at codegen time to bridge nominal
/// type differences across the three repos.
pub const CodepointRange = struct {
    first: u32,
    last: u32,
};

/// Bake-time parameters for a font resource. Carried alongside the
/// `.ttf` / `.otf` bytes into the font loader's `decode` via the
/// catalog's `WorkRequest.params` slot (`?*const anyopaque`). The
/// loader casts back to `*const engine.FontBakeParams`, then the
/// assembler-generated `FontBackendAdapter.decode` copies into the
/// graphics backend's mirror struct (labelle-gfx#258's
/// `FontBakeParams`) before calling `decodeFont`.
///
/// Defaults match the engine + gfx contracts: 16 px pixel height,
/// ASCII printable range (0x20..0x7F), 512×512 atlas.
pub const FontBakeParams = struct {
    pixel_height: f32 = 16,
    ranges: []const CodepointRange = &.{.{ .first = 0x20, .last = 0x7F }},
    atlas_width: u32 = 512,
    atlas_height: u32 = 512,
};

/// Uniform tile-grid expansion for an image resource (#675).
///
/// A tileset PNG is a regular grid — the rects are `col * tile_width,
/// row * tile_height` and nothing else — so hand-writing a
/// TexturePacker manifest that names every frame is pure bookkeeping.
/// Declaring `.grid` alongside `.image` makes the assembler synthesise
/// that manifest at generate time; from there the entry IS an ordinary
/// atlas, so loading, lazy inference, scene wiring and the ASTC/RGBA
/// texture swaps all treat it like any hand-authored sprite sheet.
///
/// ## Frame naming — public contract
///
/// Frames are named **`<resource name>/<index>`**, row-major from the
/// TOP-LEFT cell, zero-based. A resource `.name = "tiles"` on a 40 × 38
/// grid therefore provides `tiles/0` … `tiles/1519`, where
/// `index = row * cols + col`. Those strings are what a prefab's
/// `sprite_name`, a script's `findSprite`, or a Tiled GID offset must
/// spell — they are a stable, versioned part of the project format, not
/// an implementation detail. The `<name>/` prefix namespaces the frames
/// per resource so two tilesets cannot collide in the engine's flat
/// sprite table (the same path-like idiom pack atlases already use).
///
/// ## Layout — Tiled semantics
///
/// `margin` is the border on ALL FOUR edges of the image; `spacing` is
/// the gutter BETWEEN adjacent tiles (not after the last one). A cell's
/// top-left pixel is:
///
/// ```
/// x = margin + col * (tile_width  + spacing)
/// y = margin + row * (tile_height + spacing)
/// ```
///
/// which is exactly Tiled's tileset model and also how an extruded
/// atlas is laid out. The frame COUNT is derived from the image's own
/// pixel dimensions, never from a user-supplied count:
///
/// ```
/// cols = (image_width  - 2*margin + spacing) / (tile_width  + spacing)
/// rows = (image_height - 2*margin + spacing) / (tile_height + spacing)
/// ```
///
/// A grid that does not divide the image evenly is a generate-time
/// error, not a silent truncation — a tileset that is one pixel short
/// otherwise loses its whole last column with nothing to point at why.
pub const GridDef = struct {
    /// Cell width in pixels. Must be > 0.
    tile_width: u32,
    /// Cell height in pixels. Must be > 0.
    tile_height: u32,
    /// Border on all four edges, in pixels (Tiled's `margin`).
    margin: u32 = 0,
    /// Gutter between adjacent cells, in pixels (Tiled's `spacing`).
    /// Not applied after the last cell on an axis.
    spacing: u32 = 0,
};

/// Discriminator for `ResourceDef`. Picked by inspecting which of the
/// resource's path fields are populated; validation rejects entries
/// that set more than one or none. Drives the assembler's emission
/// dispatch: atlas → `loadAtlasFromMemory`, image →
/// `assets.register(…, .image, …)`, sound → `loadSoundFromMemory`,
/// font → `loadFontFromMemory`.
pub const ResourceKind = enum {
    atlas,
    /// A single LOOSE image file — no TexturePacker manifest, no
    /// sub-rects. Typically a `.png`, but codegen validation accepts
    /// any format the bundled backends' `decodeImage` handles
    /// (`.png`/`.jpg`/`.jpeg`/`.bmp`/`.tga`) plus the toolkit's two
    /// pre-converted containers (`.astc`, `.rgba`); the declared
    /// extension is what the emitted `file_type` reports. Feeds the
    /// engine's `Image` component
    /// (`labelle-engine/src/image_component.zig`) through the
    /// `AssetCatalog` `image` loader. See `ResourceDef.image`.
    image,
    sound,
    font,
    invalid,
};

/// Sentinel returned by `ResourceDef.validate` to surface what went
/// wrong with a malformed entry. The CLI maps these to actionable
/// stderr diagnostics before bailing.
pub const ResourceValidationError = enum {
    ok,
    /// No asset-path field set — caller forgot to declare what this
    /// resource points at. Tell the user to add `.json`/`.texture`
    /// (atlas), `.image`, `.sound`, or `.font`.
    no_path,
    /// More than one of `.json`+`.texture` / `.image` / `.sound` /
    /// `.font` set on the same entry. A resource is exactly one asset
    /// kind — in particular `.image` is the LOOSE-IMAGE form (a single
    /// image file, no manifest) and must not be combined with the
    /// atlas pair.
    multiple_paths,
    /// Atlas is half-declared: one of `.json` / `.texture` is set
    /// but not the other. Both are required for an atlas resource.
    atlas_incomplete,
    /// `.font_params` set on a non-font resource. Indicates a typo
    /// — e.g. user meant `.font = "..."` but wrote `.font_params`
    /// on an atlas or sound entry.
    font_params_misplaced,
    /// `.grid` set on a resource that is not a loose `.image` (#675).
    /// The grid form expands ONE image into a synthesised atlas, so it
    /// only means anything next to `.image`; on a `.sound` / `.font`,
    /// or next to an already-hand-written `.json` + `.texture` pair, it
    /// would silently do nothing.
    grid_misplaced,
    /// `.grid` declares a zero `tile_width` or `tile_height` (#675).
    /// The frame count is `image_extent / tile_extent`, so a zero cell
    /// has no defined answer — caught here rather than as a divide-by-
    /// zero inside the expansion pass.
    grid_zero_tile_size,
};

pub const ResourceDef = struct {
    name: []const u8,

    // ── Atlas (legacy image resource — JSON sprite map + PNG/RGBA texture)
    json: []const u8 = "",
    texture: []const u8 = "",

    // ── Image (#675). A LOOSE image file — one image, no TexturePacker
    // manifest, no sub-rects. `.png` is the common case; validation
    // also accepts `.jpg`/`.jpeg`/`.bmp`/`.tga` and the pre-converted
    // `.astc`/`.rgba` containers. Registered straight onto the engine's
    // `AssetCatalog` under `LoaderKind.image`, which is what the
    // engine's `Image` component
    // (`labelle-engine/src/image_component.zig`) resolves its `name`
    // against. Before this field the only way to declare an image was
    // as an `atlas`, which forced a hand-written 1-frame manifest —
    // the exact workaround `Image` was added to remove.
    //
    // Mutually exclusive with `.json`/`.texture` (that pair is the
    // atlas form of the same texture), `.sound` and `.font`.
    image: []const u8 = "",

    /// Uniform tile-grid expansion for THIS image (#675). Set it and
    /// the assembler derives a TexturePacker manifest from the image's
    /// own pixel dimensions at generate time, rewriting this entry into
    /// an ordinary `atlas` before any codegen runs — so a tileset needs
    /// no hand-written, hand-maintained frame table:
    ///
    /// ```zig
    /// .{ .name = "tiles", .image = "assets/overworld.png",
    ///    .grid = .{ .tile_width = 16, .tile_height = 16 } },
    /// ```
    ///
    /// Frames are named `<name>/<index>`, row-major, zero-based —
    /// `tiles/0`, `tiles/1`, … — see `GridDef` for the full contract
    /// and the `margin`/`spacing` (Tiled) layout rules.
    ///
    /// Only valid alongside `.image`, and only for a `.png` (the pass
    /// reads the PNG `IHDR` for the dimensions). `validate()` reports
    /// `grid_misplaced` anywhere else.
    grid: ?GridDef = null,

    // ── Sound (Phase 4, #447). `.wav` / `.ogg` path relative to the
    // project root. Mutually exclusive with the atlas / image / font paths.
    sound: []const u8 = "",

    // ── Font (Phase 4, #448). `.ttf` / `.otf` path. Pairs with
    // `font_params` to control the bake (pixel size + glyph ranges +
    // atlas dimensions). Mutually exclusive with atlas / image / sound paths.
    font: []const u8 = "",

    /// Bake parameters for font resources. Ignored on atlas/image/sound
    /// entries — `validate()` reports `font_params_misplaced` if set
    /// alongside `.json` / `.texture` / `.image` / `.sound`. Default applies
    /// when the user omits `font_params` on a font resource: 16 px,
    /// ASCII printable, 512×512 atlas — matches the engine + gfx
    /// `FontBakeParams` defaults.
    font_params: ?FontBakeParams = null,

    /// Controls whether this resource is decoded eagerly at `init()`
    /// time or deferred until a script calls
    /// `game.loadAtlasIfNeeded(name)` / `loadSoundIfNeeded(name)` /
    /// `loadFontIfNeeded(name)`.
    ///
    /// Applies to all three resource kinds. The `lazy_inference` pass
    /// (ticket #48) fills in `null` based on whether any scene's
    /// `assets:` block references the name; explicit values always
    /// win.
    ///
    /// - `null` (field omitted): the assembler picks a default.
    ///   Lazy when the resource appears in any scene's `assets:`
    ///   list, eager otherwise.
    /// - `true`: always lazy — generated init calls `register*FromMemory`.
    /// - `false`: always eager — generated init calls `load*FromMemory`.
    lazy: ?bool = null,

    /// Per-atlas ASTC block size, consumed by labelle-cli's `labelle astc`
    /// step.
    ///
    /// The ASSEMBLER does not act on it: the catalog swap is `.png` →
    /// `.astc` by path, and an `.astc` blob records its own block size in
    /// its header, so codegen is byte-identical whichever block was used.
    /// The field exists here because the typed `project.labelle` parse is
    /// strict (`ignore_unknown_fields = false`) — without it, a project
    /// that pins a per-atlas block fails to parse at all. Keep in step
    /// with labelle-cli's `ResourceDef.astc_block`.
    astc_block: ?AstcBlockSize = null,

    /// DERIVED, assembler-internal — never authored (labelle-bgfx#134).
    /// On a `.wasm` target the ASTC swap (`swapAstcTexturePaths` /
    /// `preferCompressedPackTextures`) records the atlas's ORIGINAL `.png`
    /// here when it points `.texture` at the `.astc` sibling: browser ASTC
    /// support depends on the GPU, so the generated code embeds both and
    /// picks at runtime (`pickCompressedTexture`, see `resource_loader`).
    /// Always null off wasm, so an Android APK never carries the PNG.
    ///
    /// The typed ZON parse would accept the key, so `generate` rejects (first thing,
    /// `rejectInternalResourceFields`) a game resource that arrives with it set
    /// (`error.InternalResourceField`); the pack merge never copies it.
    texture_fallback: ?[]const u8 = null,

    /// Classify which kind of asset this resource declares, based on
    /// which path fields are populated. Returns `.invalid` for empty
    /// or multi-kind entries — call `validate()` for the structured
    /// reason.
    pub fn kind(self: ResourceDef) ResourceKind {
        const has_atlas = self.json.len > 0 or self.texture.len > 0;
        const has_image = self.image.len > 0;
        const has_sound = self.sound.len > 0;
        const has_font = self.font.len > 0;
        // `.image` counts as its own kind, so `.image` + `.json` (or
        // `.image` + `.texture`) is a MIXED entry and still lands on
        // `.invalid` — the atlas pair is the manifest form of the same
        // PNG, never a companion to the loose form.
        const count: u8 = @as(u8, @intFromBool(has_atlas)) + @intFromBool(has_image) + @intFromBool(has_sound) + @intFromBool(has_font);
        if (count != 1) return .invalid;
        if (has_atlas) {
            // Both halves of the atlas pair must be set; one-without-
            // the-other is .invalid so the caller surfaces a clear
            // diagnostic instead of generating broken codegen.
            if (self.json.len == 0 or self.texture.len == 0) return .invalid;
            return .atlas;
        }
        if (has_image) return .image;
        if (has_sound) return .sound;
        return .font;
    }

    /// Structured validation result. The CLI translates the enum
    /// variants into actionable stderr diagnostics that point at the
    /// offending `name` and tell the user what to add or remove.
    pub fn validate(self: ResourceDef) ResourceValidationError {
        const has_atlas = self.json.len > 0 or self.texture.len > 0;
        const has_image = self.image.len > 0;
        const has_sound = self.sound.len > 0;
        const has_font = self.font.len > 0;
        const count: u8 = @as(u8, @intFromBool(has_atlas)) + @intFromBool(has_image) + @intFromBool(has_sound) + @intFromBool(has_font);
        if (count == 0) return .no_path;
        // Catches `.image` + `.json` / `.image` + `.texture` too: the
        // atlas pair and the loose-image form are alternatives, never a
        // pair. `multiple_paths` fires BEFORE `atlas_incomplete` so a
        // mixed entry reports the mix rather than the half-atlas.
        if (count > 1) return .multiple_paths;
        if (has_atlas and (self.json.len == 0 or self.texture.len == 0)) return .atlas_incomplete;
        if (self.font_params != null and !has_font) return .font_params_misplaced;
        // `.grid` only means something next to `.image` (#675): the pass
        // that expands it reads ONE image and synthesises the manifest.
        // On any other kind it would be silently inert, so say so.
        if (self.grid) |g| {
            if (!has_image) return .grid_misplaced;
            if (g.tile_width == 0 or g.tile_height == 0) return .grid_zero_tile_size;
        }
        return .ok;
    }
};

/// Returns true if a version string is a local path override.
pub fn isLocalVersion(version: []const u8) bool {
    return std.mem.startsWith(u8, version, "local:");
}

/// Returns the path portion of a "local:..." version string.
pub fn localVersionPath(version: []const u8) []const u8 {
    return version["local:".len..];
}

/// Whether `version` looks like a semantic version number — i.e. it starts
/// with a digit (`1.2.3`, `0.31.0`, `2`). This is the RELEASE predicate the
/// version gates compare; the git-ref mapping (`isTagVersion`) also
/// accepts pre-release/build-suffixed semver (#783).
pub fn isSemverVersion(version: []const u8) bool {
    // A package release version is digits and dots only, with at least
    // one dot (`1.13.0`, `0.31.0`). "Starts with a digit" was too loose
    // — a digit-leading branch ref like `159-fix` or `2026/dev` would be
    // mis-classified and clone-mangled into `v159-fix` (#159 review).
    if (version.len == 0 or !std.ascii.isDigit(version[0])) return false;
    var has_dot = false;
    for (version) |c| {
        if (c == '.') {
            has_dot = true;
        } else if (!std.ascii.isDigit(c)) {
            return false;
        }
    }
    return has_dot;
}

/// Parse a release-shaped version pin into a `std.SemanticVersion`.
///
/// Pins reaching the floor checks are NOT all `build.zig` literals —
/// `*_VERSION` carries any `-D*_version=` override, and `project.labelle`
/// carries whatever the user wrote — so this cannot assume the strict
/// `X.Y.Z` form `std.SemanticVersion.parse` demands. `isSemverVersion`
/// (digits-and-dots, >= 1 dot) also admits the abbreviated `X.Y` release
/// form, which the rest of the version-resolution code accepts:
/// `scene_manifest.engineSupportsTargetOverrides` normalizes it by
/// appending `.0`, and this does the same rather than inventing a second
/// convention.
///
/// A pre-release or build-suffixed pin (`0.31.0-rc.1`, `2.0.0+ci.5` — a
/// fetchable tag since #783, see `isTagVersion`) is judged as its
/// `MAJOR.MINOR.PATCH`: the suffix is dropped. For build metadata that is
/// the spec (it does not affect precedence). For a pre-release it is the
/// gates' deliberate choice: as a floor's SUBJECT it can only fire a floor
/// early (conservative); as a REQUIREMENT, `2.1.0-rc.1` passes a
/// `>= 2.1.0` floor (permissive, like every other dev pin) while
/// `2.0.0-rc.1` still fails it.
///
/// A dotted string that is still unparsable after padding (`1.2.3.4`, which
/// `isSemverVersion` also admits) returns `error.UnparsableVersionPin` with
/// the offending value named — a readable failure instead of the
/// `catch unreachable` crash this used to take (#683 review).
pub fn parsePin(version: []const u8) error{UnparsableVersionPin}!std.SemanticVersion {
    if (std.SemanticVersion.parse(version)) |parsed| {
        var v = parsed;
        v.pre = null;
        v.build = null;
        return v;
    } else |_| {}
    var buf: [64]u8 = undefined;
    const padded = std.mem.print(&buf, "{s}.0", .{version}) catch {
        std.debug.print("version pin '{s}' is too long to normalize\n", .{version});
        return error.UnparsableVersionPin;
    };
    return std.SemanticVersion.parse(padded) catch {
        std.debug.print(
            "version pin '{s}' is not a usable release version (want `X.Y.Z` or `X.Y`)\n",
            .{version},
        );
        return error.UnparsableVersionPin;
    };
}

/// `pin >= floor` on two release-shaped version strings — the primitive
/// under `init_cmd`'s curated-trio / backend-core floor guards and
/// `material_pipeline`'s contract gate (moved here from `init_cmd.zig`,
/// PR #733, so the generate-time check shares the exact comparison).
pub fn pinAtLeast(pin: []const u8, floor: []const u8) error{UnparsableVersionPin}!bool {
    const p = try parsePin(pin);
    const f = try parsePin(floor);
    return p.order(f) != .lt;
}

/// The comparable identity of a package `repo` field: the remote with any
/// `git+` prefix, its scheme, any `?query`/`#fragment`, any trailing `/` and
/// a trailing `.git` removed.
///
/// `parseProjectConfig` preserves `PluginDep.repo` VERBATIM, and the fetch
/// path accepts every spelling of the same remote —
/// `github.com/labelle-toolkit/labelle-bgfx`,
/// `https://github.com/labelle-toolkit/labelle-bgfx` and either with a
/// `.git` suffix all clone the same repository. Any gate that asks "is this
/// the official provider?" must therefore compare the NORMALIZED form
/// (#742): comparing the raw string treated the `https://…/….git` spelling
/// of the official repo as a third-party provider and skipped the floor
/// checks that exist to name a bad pin.
///
/// THE SINGLE NORMALIZER (#746 review). `cache/fetch.zig`'s `repoHostPath`
/// — the function that decides which repository is actually CLONED — used
/// to carry its own copy of this logic, and the copies had drifted: the
/// fetcher stripped `git+` and `?query`/`#fragment`, this one did not. So
/// `git+https://github.com/labelle-toolkit/labelle-bgfx?ref=main` FETCHED
/// the official backend while every floor gate classified it as a custom
/// provider and waved incompatible release pins through. `repoHostPath` now
/// delegates here, so the identity a gate compares is by construction the
/// identity the fetcher resolves.
///
/// A `local:` path is NOT a remote — it is a filesystem checkout resolved
/// elsewhere — so it is returned untouched (scheme stripping would mangle
/// it, and two different local paths must never compare equal to a remote).
pub fn normalizeRemote(repo: []const u8) []const u8 {
    if (std.mem.startsWith(u8, repo, "local:")) return repo;
    var r = repo;
    if (std.ascii.startsWithIgnoreCase(r, "git+")) r = r["git+".len..];
    inline for (.{ "https://", "http://", "git://", "ssh://" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(r, scheme)) {
            r = r[scheme.len..];
            break;
        }
    }
    // A `?ref=`/`#sha` suffix selects a REVISION of the same repository, so
    // it is not part of the repository's identity — and the fetch path drops
    // it before cloning.
    if (std.mem.indexOfAny(u8, r, "?#")) |i| r = r[0..i];
    while (r.len > 0 and r[r.len - 1] == '/') r = r[0 .. r.len - 1];
    if (std.mem.endsWith(u8, r, ".git")) r = r[0 .. r.len - ".git".len];
    return r;
}

/// Two `repo` fields naming the same repository. Host is compared
/// case-INSENSITIVELY (DNS is case-folding); the path after it is compared
/// exactly, because forge paths are case-sensitive on every forge the
/// registry talks to — folding it would make `labelle-toolkit/Foo` and
/// `labelle-toolkit/foo` the same repo when they are not. `local:` paths
/// compare verbatim.
pub fn sameRemote(a: []const u8, b: []const u8) bool {
    const x = normalizeRemote(a);
    const y = normalizeRemote(b);
    if (std.mem.startsWith(u8, x, "local:") or std.mem.startsWith(u8, y, "local:")) return std.mem.eql(u8, x, y);
    const xs = std.mem.indexOfScalar(u8, x, '/') orelse x.len;
    const ys = std.mem.indexOfScalar(u8, y, '/') orelse y.len;
    if (!std.ascii.eqlIgnoreCase(x[0..xs], y[0..ys])) return false;
    return std.mem.eql(u8, x[xs..], y[ys..]);
}

test "normalizeRemote/sameRemote fold every spelling of one remote, keep distinct repos distinct — #742" {
    // The mechanism: the SPELLING is normalized away, so the official-repo
    // gate sees one identity for all four forms the fetch path accepts.
    const canonical = "github.com/labelle-toolkit/labelle-bgfx";
    inline for (.{
        "github.com/labelle-toolkit/labelle-bgfx",
        "https://github.com/labelle-toolkit/labelle-bgfx",
        "https://github.com/labelle-toolkit/labelle-bgfx.git",
        "github.com/labelle-toolkit/labelle-bgfx.git",
        "http://github.com/labelle-toolkit/labelle-bgfx/",
        "git://GitHub.com/labelle-toolkit/labelle-bgfx.git",
        "GITHUB.COM/labelle-toolkit/labelle-bgfx",
        // A `?ref=`/`#sha` suffix selects a REVISION, not a repository, and
        // `cache/fetch.zig` drops it before cloning — so the gates must fold
        // it away too, or a `git+https://…?ref=main` spelling FETCHES the
        // official backend while every floor check calls it third-party
        // (#746 review).
        "git+https://github.com/labelle-toolkit/labelle-bgfx?ref=main",
        "git+https://github.com/labelle-toolkit/labelle-bgfx.git?ref=v0.21.0",
        "https://github.com/labelle-toolkit/labelle-bgfx#deadbeef",
        "git+https://github.com/labelle-toolkit/labelle-bgfx/?ref=main#frag",
    }) |spelling| {
        try std.testing.expect(sameRemote(spelling, canonical));
        try std.testing.expect(sameRemote(canonical, spelling));
    }
    try std.testing.expectEqualStrings(canonical, normalizeRemote("https://github.com/labelle-toolkit/labelle-bgfx.git"));

    // A genuinely different repo stays different — including a fork with the
    // same trailing name, a case-differing PATH, and another host.
    inline for (.{
        "github.com/acme/labelle-bgfx",
        "https://github.com/acme/labelle-bgfx.git",
        "github.com/labelle-toolkit/labelle-bgfx-fork",
        "github.com/labelle-toolkit/Labelle-Bgfx",
        "gitlab.com/labelle-toolkit/labelle-bgfx",
    }) |other| {
        try std.testing.expect(!sameRemote(other, canonical));
    }

    // `local:` is a checkout path, not a remote: untouched, and never equal
    // to a remote that happens to normalize similarly.
    try std.testing.expectEqualStrings("local:../labelle-bgfx.git", normalizeRemote("local:../labelle-bgfx.git"));
    try std.testing.expect(sameRemote("local:../labelle-bgfx", "local:../labelle-bgfx"));
    try std.testing.expect(!sameRemote("local:../labelle-bgfx", "local:../other"));
    try std.testing.expect(!sameRemote("local:github.com/labelle-toolkit/labelle-bgfx", canonical));
}

/// Package `version` → git ref, and the predicate behind it (#159, #783).
/// See `version_ref.zig`.
pub const versionToGitRef = version_ref.versionToGitRef;
pub const isTagVersion = version_ref.isTagVersion;
const version_ref = @import("version_ref.zig");

test {
    _ = version_ref;
}

// ── Per-feature engine-version gates ────────────────────────────────────

/// Whether a pinned engine version is known to carry a given feature.
///
/// Compat checking between the assembler and the engine is MAJOR-only
/// (labelle-cli#269), so "new assembler + old engine pin" is a legal
/// combination — every feature that needs a specific engine release must
/// gate on it explicitly. `unverifiable` is the deliberate middle ground:
/// a `local:` override or a branch pin is a dev setup that may well carry
/// the feature, so it is never hard-rejected — but a caller whose failure
/// mode would otherwise be SILENT can still say so out loud.
pub const FeatureSupport = enum {
    /// A release-shaped pin at or above the minimum.
    yes,
    /// Not a release pin (`local:…`, a branch ref): cannot be compared.
    unverifiable,
    /// A release-shaped pin below the minimum.
    no,
};

/// Classify `engine_version` against a feature's `min` release.
///
/// PERMISSIVE on anything unparseable (`local:` overrides, branch pins):
/// these gates exist to catch the "new assembler, old engine pin" skew,
/// not to punish a deliberate dev setup — such pins come back
/// `unverifiable`, never `no`.
pub fn engineFeatureSupport(engine_version: []const u8, comptime min: []const u8) FeatureSupport {
    // Classify with the repo's own release predicate FIRST: a pre-release
    // pin like `2.10.0-feature` (fetched as the tag `v2.10.0-feature`,
    // #783) sorts below its release, yet a pre-release is how a feature is
    // used before it ships — comparing it would hard-reject a pin that may
    // well carry the feature (codex round 3 on #650). Only true release
    // pins are compared.
    if (!isSemverVersion(engine_version)) return .unverifiable;
    const min_ver = std.SemanticVersion.parse(min) catch unreachable;
    // A release-shaped pin that SemanticVersion cannot parse is the
    // abbreviated `X.Y` form (isSemverVersion admits digits+dots with ≥1
    // dot) — normalize by appending `.0` and retry. Still unparsable (e.g.
    // `1.2.3.4`) → FAIL CLOSED: once the release predicate matched,
    // treating parse failure as a branch pin would let an old-release pin
    // bypass the gate (codex round 4 on #650).
    const pin = std.SemanticVersion.parse(engine_version) catch blk: {
        var buf: [64]u8 = undefined;
        const padded = std.mem.print(&buf, "{s}.0", .{engine_version}) catch return .no;
        break :blk std.SemanticVersion.parse(padded) catch return .no;
    };
    return if (pin.order(min_ver) != .lt) .yes else .no;
}

test "engineFeatureSupport: release pins compare, dev pins stay unverifiable" {
    try std.testing.expectEqual(FeatureSupport.yes, engineFeatureSupport("2.11.0", "2.11.0"));
    try std.testing.expectEqual(FeatureSupport.yes, engineFeatureSupport("2.14.1", "2.14.0"));
    try std.testing.expectEqual(FeatureSupport.no, engineFeatureSupport("2.10.9", "2.11.0"));
    // Abbreviated `X.Y` release pins normalize to `X.Y.0`.
    try std.testing.expectEqual(FeatureSupport.yes, engineFeatureSupport("2.14", "2.14.0"));
    try std.testing.expectEqual(FeatureSupport.no, engineFeatureSupport("2.13", "2.14.0"));
    // Four-component garbage that still looks release-shaped fails closed.
    try std.testing.expectEqual(FeatureSupport.no, engineFeatureSupport("1.2.3.4", "2.14.0"));
    // Dev setups are never hard-rejected.
    try std.testing.expectEqual(FeatureSupport.unverifiable, engineFeatureSupport("local:../labelle-engine", "2.14.0"));
    try std.testing.expectEqual(FeatureSupport.unverifiable, engineFeatureSupport("main", "2.14.0"));
    try std.testing.expectEqual(FeatureSupport.unverifiable, engineFeatureSupport("834-tsx-resolver", "2.14.0"));
}

test "isSemverVersion: classifies version strings" {
    try std.testing.expect(isSemverVersion("1.0.0"));
    try std.testing.expect(isSemverVersion("0.31.0"));
    try std.testing.expect(!isSemverVersion("dev"));
    try std.testing.expect(!isSemverVersion("main"));
    try std.testing.expect(!isSemverVersion(""));
    // Digit-leading branch refs are not semver.
    try std.testing.expect(!isSemverVersion("159-fix"));
    try std.testing.expect(!isSemverVersion("2026/dev"));
    try std.testing.expect(!isSemverVersion("159")); // no dot — treated as a ref
}

// ── GUI Plugin System ────────────────────────────────────────────────

/// GUI plugin reference as declared in project.labelle.
/// Parsed from ZON: `.gui = .{ .path = "../plugins/imgui" }` or
/// `.gui = .{ .package = "labelle_imgui", .version = "0.2.0" }`.
/// `.gui = .{ .plugin = "imgui" }` — references a declared plugin by name.
/// When null in ProjectConfig, means no GUI (StubGui).
pub const GuiPlugin = struct {
    path: ?[]const u8 = null,
    /// Reference a declared plugin by name (from .plugins list).
    plugin: ?[]const u8 = null,
    package: ?[]const u8 = null,
    version: ?[]const u8 = null,
    url: ?[]const u8 = null,
    hash: ?[]const u8 = null,
};

/// How a GUI plugin renders — determines whether a bridge is needed.
pub const RenderingMode = enum { render_interface, raw_backend };

/// Lifecycle hooks declared by a GUI plugin.
pub const GuiLifecycle = struct {
    init: bool = false,
    shutdown: bool = false,
};

/// Resolved GUI plugin — populated by the CLI after parsing project.labelle
/// and reading the plugin's gui.labelle manifest. Generators use this,
/// not the raw GuiPlugin reference.
pub const ResolvedGui = struct {
    name: []const u8,
    rendering: RenderingMode,
    lifecycle: GuiLifecycle = .{},
    plugin_dir: []const u8,
    /// Absolute path to bridge directory (raw_backend only).
    bridge_dir: ?[]const u8 = null,
    /// Bridge artifact name (e.g., "rlimgui_bridge", "nuklear_raylib_bridge").
    bridge_artifact: []const u8 = "",
};

/// One declared post-fx pass in `project.labelle`'s `.post_fx` list — a
/// tagged union so each kind carries ONLY its own friendly params (RFC §2.5).
/// zon parse rejects a param that doesn't belong to the chosen kind (real
/// per-kind validation, no silent-ignore footgun) — the union tag IS the kind.
/// Codegen maps these into the flat runtime `PostPassUniforms` per RFC §2.2.
///
/// Authoring shape:
///     .post_fx = .{
///         .{ .bloom = .{ .threshold = 0.8, .intensity = 1.0, .radius = 1.0 } },
///         .{ .crt = .{ .curvature = 0.1, .scanline = 0.5, .mask = 0.3, .aberration = 0.2 } },
///     },
/// The KIND of a post-fx pass — the `PostFxPass` union tag promoted to a NAMED
/// enum so a backend manifest can advertise the passes it implements as data
/// (`.post_fx_passes = .{ .bloom, .crt }`) and the resolve-time capability check
/// (`capabilities.warnUnsupportedPostFx`) can compare a declared pass's kind
/// against that advertised list (labelle-gfx#305 P3, RFC §4 — the `.capabilities`
/// manifest mirror). Tag names MUST match the backends' `.post_fx_passes`
/// spelling and the engine-side `PostPass.kind`.
pub const PostFxKind = enum { bloom, vignette, color_grade, crt };

pub const PostFxPass = union(PostFxKind) {
    bloom: struct { threshold: f32 = 0, intensity: f32 = 0, radius: f32 = 0 },
    vignette: struct { intensity: f32 = 0, radius: f32 = 0, softness: f32 = 0, tint: [3]f32 = .{ 0, 0, 0 } },
    color_grade: struct { strength: f32 = 0, lut: u32 = 0 },
    crt: struct { curvature: f32 = 0, scanline: f32 = 0, mask: f32 = 0, aberration: f32 = 0 },
};

/// One `.prebuild` entry in `project.labelle` — a command run BEFORE
/// generation so a project can declare that an asset or a script is
/// GENERATED rather than hand-written (sprite atlases, tilemap tables,
/// localisation tables, shaders).
///
/// SCHEMA ONLY — THE ASSEMBLER NEVER READS OR EXECUTES THESE STEPS.
/// The field exists here purely so the strict manifest parse
/// (`plugin_params.parseProjectConfig`, `ignore_unknown_fields = false`)
/// stops rejecting a manifest that declares it. Execution is owned by
/// `labelle-cli` (`src/cli/prebuild.zig`, labelle-cli#361), and MUST stay
/// there: only the CLI orchestrates the build, so only the CLI can run a
/// step *before* it invokes this binary. If you find yourself about to
/// "finish" this feature in the assembler, you are in the wrong process —
/// by the time the assembler runs, the moment to regenerate the inputs has
/// already passed. See labelle-assembler#677.
///
/// The shape mirrors the CLI's `PrebuildStep` field-for-field; changing it
/// on one side only would make a manifest parse in one tool and fail in the
/// other, which is strictly worse than today's clean rejection.
///
/// ```zon
/// .prebuild = .{
///     .{
///         .run = .{ "python3", "tools/gen_tiles.py" },
///         .inputs = .{ "tools/gen_tiles.py", "tools/OverworldTileset.tsx" },
///         .outputs = .{ "assets/out.png", "scripts/tiles_data.zig" },
///     },
/// },
/// ```
pub const PrebuildStep = struct {
    /// argv, executed verbatim by the CLI: no shell, no env expansion, no
    /// globbing. `argv[0]` resolves on PATH or as a path relative to the
    /// project root.
    run: []const []const u8 = &.{},
    /// Source files the step reads, relative to the project root. Feeds the
    /// CLI's mtime staleness check only.
    inputs: []const []const u8 = &.{},
    /// Files the step writes, relative to the project root. The CLI skips a
    /// step when every output exists and is at least as new as every input.
    outputs: []const []const u8 = &.{},
};

/// One explicit dispatch-rank declaration for a hook receiver
/// (labelle-assembler#723, `docs/design/hook-handler-ordering.md` §4).
///
/// `handler` is a receiver **id** — the receiver's source path relative
/// to the generated target root, without the `.zig` extension:
///   - game-root hook → `hooks/<stem>` (`hooks/animation_hooks`)
///   - pack hook      → `<pack import prefix>/hooks/<stem>`
///                      (`packs/citizens/hooks/needs_hooks`)
///   - flow handler   → `<import base><rel path>` minus `.zig`
///                      (`scripts/flows/hit_counter`)
///
/// It must match a discovered receiver exactly; a handler that matches
/// nothing is `error.UnknownHookOrderHandler`, not a silent no-op (a
/// silently-ignored ordering declaration is the exact failure this
/// contract exists to remove).
pub const HookOrderEntry = struct {
    handler: []const u8,
    /// Dispatch rank. HIGHER RUNS EARLIER; `0` (the default) is the
    /// undeclared bucket. The full sort key is `(rank descending,
    /// baseline index ascending)` over the default sequence, stable — so
    /// a positive rank promotes a receiver ahead of every rank-0 one
    /// (crossing the root/pack/flow group boundary), a negative rank
    /// demotes it behind them, and everything nobody declared keeps its
    /// relative order.
    rank: i32 = 0,
};

/// Opt-in hook tracing (labelle-engine#858). ABSENT means off, and off
/// is the default: an unset `.trace` emits nothing at all, so generated
/// output for every existing project is byte-identical to before this
/// existed.
///
/// Mirrors `engine.HookTraceOptions` field for field. The engine reads
/// the declaration off the compilation ROOT, and the assembler owns
/// `main.zig`, so this is the only place a generated project can turn
/// tracing on.
pub const HookTraceConfig = struct {
    /// Records the in-process ring retains. `0` is legal and means
    /// sink-only. Storage is `ring_capacity * @sizeOf(Record)` bytes
    /// inline on `Game`, which is the whole memory cost.
    ring_capacity: usize = 128,
    /// Per-record byte budget for rendered payload scalars. `0` (the
    /// default) removes the payload buffer AND the comptime field walk
    /// from every trace call site.
    payload_capacity: usize = 0,
};

/// Opt-in hook-dispatch configuration (labelle-assembler#723).
///
/// `MergeHooks` takes ONE receiver tuple, walked in tuple order for
/// EVERY event, so ordering here is per-RECEIVER and global across
/// events — not per event. An empty `order` (the default, and the shape
/// every project without a `.hooks` key parses to) leaves the generated
/// receiver tuple byte-identical to the pre-#723 assembler.
pub const HooksConfig = struct {
    order: []const HookOrderEntry = &.{},
    /// `null` (default) = tracing off, nothing emitted.
    trace: ?HookTraceConfig = null,
};

pub const ProjectConfig = struct {
    name: []const u8,
    description: []const u8 = "",
    version: []const u8 = "0.1.0",
    title: []const u8 = "LaBelle v2",
    width: u32 = 800,
    height: u32 = 600,
    target_fps: u32 = 60,
    /// The built-in backend tag. OPTIONAL so an ABSENT `.backend` is
    /// distinguishable from an explicit one: read it through
    /// `effectiveBackend()`, never directly. An absent `.backend` (and no
    /// `.backend_package`) resolves to `default_backend` — bgfx since
    /// 2026-09-27; it was raylib before. See `effectiveBackend`.
    backend: ?Backend = null,
    /// External graphics backend declared by NAME + package (epic #386 Phase 5,
    /// the open-config seam). When set, the backend is *external*: it is named
    /// and located through the plugin-resolution infra (the registry +
    /// `resolvePlugin`) exactly like a plugin, and the closed `.backend` enum is
    /// IGNORED. When null (the default), the built-in `.backend` enum is the
    /// selection — that fast-path is unchanged and byte-identical.
    ///
    /// Reuses `PluginDep` so an external backend can live anywhere a plugin can:
    /// a `local:../path` checkout, an `@libs/...` in-project dir, or a fetched
    /// `github` repo. The package follows the SAME `backends/{name}` convention
    /// the registry derives (`labelle_{name}` zon dep, `labelle-{name}` link),
    /// and MUST ship a `backend.manifest.zon` — the manifest splice is its only
    /// codegen route (see `isExternal` / `backend_registry.resolveBackendPackage`).
    backend_package: ?PluginDep = null,
    /// Capabilities the project EXPLICITLY requires of its resolved backend
    /// provider (RFC "Capability negotiation", §1668). This is the explicit
    /// half of the required set; the other half is DERIVED by the assembler
    /// from the platform / GUI / asset-compression selection (see
    /// `capabilities.requiredCapabilities`). A CI screenshot target, whose
    /// need isn't derivable from a `project.labelle` field, declares
    /// `.requires = &.{ .screenshots }` here. Defaults empty — an ordinary
    /// desktop project derives everything and lists nothing.
    requires: []const Capability = &.{},
    platform: Platform = .desktop,
    /// Logical Y-axis convention (RFC-Y-AXIS-CONVENTION / epic
    /// labelle-engine#640). Emitted onto the generated game's
    /// `engine.GameConfigWithYAxis(..., .up|.down)` call. Optional in the
    /// struct so the assembler can detect an *absent* key and raise the
    /// transition-release unset-guard (`requireYAxis`) — an unset `.y_axis`
    /// must be a hard error so no existing game silently flips. Existing
    /// (y-up) games declare `.y_axis = .up`; new screen-native projects use
    /// `.y_axis = .down`.
    y_axis: ?YAxis = null,
    ecs: EcsChoice = .mock,
    /// Desktop gamepad source. `.auto` stages + links + routes the shared SDL
    /// desktop gamepad source for raylib/sokol/bgfx desktop; `.none` opts out
    /// entirely (no SDL, truly-disabled gamepad). See `GamepadSource`.
    ///
    /// OPTIONAL so an ABSENT key (`null`) is distinguishable from an explicit
    /// `.auto`: the two must resolve differently on bgfx. NEVER read this field
    /// directly — always go through `effectiveGamepad()`, which applies the
    /// backend-aware default (bgfx/wgpu → `.none`, all other desktop backends
    /// → `.auto`). See that method for the rationale.
    gamepad: ?GamepadSource = null,
    /// Opt into SDL's HIDAPI raw-HID driver for the desktop gamepad source.
    /// HIDAPI decodes Nintendo/8BitDo Switch-mode pads that GLFW/sokol can't,
    /// but its per-connect device init blocks the render thread for ~2-3s on
    /// some platforms (notably macOS Bluetooth Xbox pads). OFF by default — the
    /// OS-native controller driver handles Xbox/PlayStation/standard pads with
    /// no hitch. Set `true` only when you need Switch raw-HID decode and accept
    /// the connect stall. No effect when `gamepad = .none`.
    gamepad_hidapi: bool = false,
    /// Explicit hook-receiver dispatch order (labelle-assembler#723).
    /// Opt-in: the default empty `.order` reproduces the historical
    /// discovery-driven sequence exactly. See `HooksConfig` and
    /// `docs/design/hook-handler-ordering.md`.
    hooks: HooksConfig = .{},

    /// Plugin-event folding policy (labelle-assembler#630). `.consumed`
    /// (default) folds only events something in the project references —
    /// see `PluginEventsMode`; `.all` restores unconditional folding.
    plugin_events: PluginEventsMode = .consumed,
    /// GUI plugin reference — parsed from project.labelle.
    /// null means no GUI (StubGui injected).
    gui: ?GuiPlugin = null,
    layers: []const LayerDef = &.{
        .{ .name = "background", .order = 0, .space = .screen },
        .{ .name = "world", .order = 1, .space = .world },
        .{ .name = "ui", .order = 2, .space = .screen },
    },

    // Framework version pinning (defaults from versions.zon)
    core_version: []const u8 = CORE_VERSION,
    engine_version: []const u8 = ENGINE_VERSION,
    gfx_version: []const u8 = GFX_VERSION,
    labelle_version: []const u8 = CLI_VERSION,

    /// Explicit initial prefab name. When set, the generator emits this prefab for
    /// startup instead of relying on filesystem scan order (`jsonc_scene_names[0]`,
    /// i.e. the first discovered scene in `scenes/*.jsonc`). Part of RFC #560
    /// (unify scenes and prefabs): `.initial_scene` was renamed to `.initial_prefab`
    /// for symmetry with the unified vocabulary.
    initial_prefab: ?[]const u8 = null,
    /// Deprecated legacy alias for `initial_prefab`. Still accepted in `project.labelle`
    /// for one or two release cycles (RFC #560 / issue #565). When both are present,
    /// `initial_prefab` wins. Prefer reading `resolvedInitialPrefab()` instead of this
    /// field directly so the legacy alias is honored consistently.
    initial_scene: ?[]const u8 = null,
    /// Who honours `labelle run --scene=<name>` (assembler#751). The CLI
    /// passes the name at RUNTIME, as `LABELLE_SCENE` → `engine.requestedScene()`
    /// (cli#229/#243/#244), never to this generator — so the startup still
    /// boots the initial prefab, and something has to switch afterwards.
    ///
    /// - `.generated` (default): the generated frame loop does it, retrying
    ///   `setScene(requested)` each tick until the scene's assets are resident
    ///   and the switch lands (the same retry a loading controller does), and
    ///   warns once when the name is not a registered scene.
    /// - `.project`: the project's own loading controller reads
    ///   `engine.requestedScene()` itself, so the generated loop stays out of it
    ///   (two switchers would fight over the boot scene).
    scene_override: SceneOverride = .generated,
    /// Sprite atlas resources — each entry declares a named atlas with frame data and texture.
    resources: []const ResourceDef = &.{},
    /// Commands the CLI runs — in declared order, project root as cwd —
    /// BEFORE it invokes this binary (labelle-cli#361 / #677). Accepted by
    /// the schema so the strict parse admits the manifest; deliberately
    /// UNREAD by the assembler — see `PrebuildStep` for why execution
    /// cannot live in this process. Empty by default: a project without
    /// `.prebuild` behaves exactly as before.
    prebuild: []const PrebuildStep = &.{},
    /// Initial post-fx stack, seeded at startup via `g.setPostFx(...)`
    /// (labelle-gfx#305 P2 Slice C). Empty ⇒ no emission. Runtime API on the
    /// engine can still mutate the stack later.
    post_fx: []const PostFxPass = &.{},
    /// Per-platform texture-compression selection. When a platform is set to
    /// `.astc`, the generator references each atlas's pre-converted `<name>.astc`
    /// sibling (produced by `labelle astc`) instead of the source `.png`, so the
    /// engine uploads GPU-native compressed blocks with zero CPU decode
    /// (labelle-gfx#269 / #340). Defaults to `.png` everywhere — fully opt-in,
    /// and falls back to the `.png` when no `.astc` sibling exists.
    asset_compression: AssetCompression = .{},

    /// Project app icon / launch image, as a path relative to the project
    /// root (e.g. `"assets/icon.png"`).
    ///
    /// Today this field only governs default-icon injection: when it is
    /// null or empty the assembler injects a bundled default "Labelle"
    /// branded icon so a freshly scaffolded game doesn't surface a blank
    /// OS window icon / stock Android launcher icon (issue #66); setting
    /// a non-empty path suppresses the default. Wiring the icon through
    /// to the platform launcher (Android `ic_launcher` mipmaps, desktop
    /// window icon) is a follow-up.
    app_icon: ?[]const u8 = null,
    /// `CFBundleVersion` that `labelle bundle` writes, overriding the CLI's
    /// derived `<major+1>.<minor>.<patch>` rule (labelle-cli#363). `""` means
    /// unset. Read by the CLI only (packaging is a CLI job); accepted here so
    /// the strict manifest parse does not reject a project that sets it.
    /// Deliberately UNREAD by the assembler, like `.prebuild`.
    build_number: ?[]const u8 = null,
    /// When true, the window is created hidden (no visible window). Useful for headless testing in CI.
    hidden: bool = false,
    /// When true, embed scene files into the binary via @embedFile (for release builds).
    /// Plugins — each declares its repo and version. Empty = no plugin deps.
    plugins: []const PluginDep = &.{},
    /// Provider-owned JSON settings; shared with the CLI project schema.
    provider_config: []const @import("provider_settings.zig").Entry = &.{},

    /// Game states for the state machine. Scripts in `scripts/<state>/` only run
    /// when that state is active. First element is the initial state.
    /// Defaults to a single "running" state when omitted.
    states: []const []const u8 = &.{"running"},

    /// DEPRECATED `.ios` block — kept only so an emptied `.ios = .{}` parses;
    /// every former key moved to `providers/ios.json` (labelle-ios provider,
    /// labelle-cli#471 I4) and fails with a hint (`ios_moved_keys.zig`).
    /// Codegen never reads it.
    ios: ?IosConfig = null,

    /// Android configuration — parsed from project.labelle `.android` section.
    android: ?AndroidConfig = null,

    /// i18n configuration — parsed from project.labelle `.i18n` section
    /// (RFC-I18N §8, labelle-engine#811). Mandatory whenever `locales/`
    /// exists: a game's shipping language is a product decision, not
    /// something the build should guess from a filename.
    i18n: ?I18nConfig = null,

    /// Pinned assembler version (Phase 3 of RFC #122).
    /// When set, the CLI resolves the assembler binary from the cache at
    /// `~/.labelle/assembler/<version>/labelle-assembler` instead of using
    /// the in-process generator. The LABELLE_ASSEMBLER env var overrides this.
    assembler_version: ?[]const u8 = null,

    /// Resolved GUI plugin — populated by the CLI after reading gui.labelle manifest.
    /// NOT parsed from ZON. Generators check this field, not `gui`.
    resolved_gui: ?ResolvedGui = null,

    /// Editor-preview build (labelle-studio Play mode, wasm only). Not meant
    /// to be set in `project.labelle` — activated per-generation by the
    /// `LABELLE_EDITOR_PREVIEW=1` env var (read in `generate`; the studio
    /// spawns `labelle build --platform=wasm` with it set and the env
    /// propagates through the CLI into the assembler child) or by the
    /// assembler's own `--editor-preview` flag. When true AND the platform is
    /// wasm, the generated wasm main.zig binds the engine's `editor_api`
    /// (bind / shouldTick sim gate / per-frame editor sync) and the generated
    /// build.zig threads `.editor_preview = true` into the backend hook's
    /// `post_wire` so the emcc link keeps the `editor_*` exports alive.
    /// `generate` normalizes this OFF for every non-wasm platform, so a
    /// stray env var can never perturb a desktop/android/ios build.
    editor_preview: bool = false,

    /// Threaded web build (Emscripten pthreads, labelle-web#24). Like
    /// `editor_preview`, NOT meant to be set in `project.labelle`: activated
    /// per-generation by `LABELLE_WASM_THREADS=1` (the web provider runs its
    /// threaded build with it set, next to a single-threaded fallback build)
    /// or by the assembler's own `--wasm-threads` flag, and normalized OFF for
    /// every non-wasm platform. When true, the generated wasm build.zig gives
    /// the target the `atomics` + `bulk_memory` features, marks EVERY module
    /// in the graph `single_threaded = false` (Zig defaults wasm to
    /// single-threaded even with +atomics), and threads `.wasm_threads =
    /// true` into the backend hook's `post_wire` so emcc links pthreads.
    wasm_threads: bool = false,

    /// Check if a plugin is enabled by name.
    pub fn hasPlugin(self: ProjectConfig, name: []const u8) bool {
        for (self.plugins) |p| {
            if (std.mem.eql(u8, p.name, name)) return true;
        }
        return false;
    }

    /// Get a plugin by name.
    pub fn getPlugin(self: ProjectConfig, name: []const u8) ?PluginDep {
        for (self.plugins) |p| {
            if (std.mem.eql(u8, p.name, name)) return p;
        }
        return null;
    }

    /// Returns true if a GUI plugin is resolved and active.
    pub fn hasGui(self: ProjectConfig) bool {
        return self.resolved_gui != null;
    }

    /// Provider package a BUILT-IN `.backend` enum tag resolves to. As of #386
    /// Phase 6c ALL six backends are extracted out-of-tree, so every arm returns
    /// a provider package and production codegen is fully backend-agnostic. The
    /// return type stays optional for callers, but there are no `null` arms.
    ///
    /// This is the enum-as-shorthand seam (epic #386, Phase 5): the closed
    /// `Backend` enum stays as the backward-compatible spelling, but a tag is
    /// just a *shorthand* for a provider. `.backend = .<tag>` transparently
    /// resolves to the fetched package (`isExternal()` ⇒ true) with no
    /// project-config change.
    pub fn builtinProvider(backend: Backend) ?PluginDep {
        return switch (backend) {
            // Extracted out-of-tree (#386 Phase 6c) — `.backend = .<tag>` resolves
            // to the provider package, not a bundled slot.
            // 0.6.x ships the editor-preview wasm template holes + hook field
            // (labelle-bgfx#25, comment fix in 0.6.2) — paired with this
            // assembler's LABELLE_EDITOR_PREVIEW support so a preview build
            // resolves a hole-bearing backend. 0.6.3 grows the emcc export
            // list with `_editor_set_state` (editor contract v1.1). 0.6.4
            // declares the bgfx-Android callback lifecycle SHAPE in its v2
            // manifest (#461), so the assembler selects it from data instead of
            // the `is_bgfx_android` enum branch. The hole-bearing wasm template
            // requires assembler ≥ 0.74.0. 0.6.5 honors an external EMSDK for a
            // host-managed emsdk (assembler#535 / labelle-studio#25) — paired
            // with this assembler's EMSDK-aware preflight (#536). 0.6.6 =
            // labelle-bgfx#30 fix: don't auto-select Direct3D on Windows (was
            // crashing at first sprite draw — engine#683) + #31 desktop-video
            // Windows fix.
            //
            // 0.20.0 was the LOWEST bgfx release that survived labelle-core
            // v1.32.0's `MaterialEffect.pixel_water` (exhaustive switches in
            // every earlier bgfx lacked the arm; #731 follow-up). Its HARD
            // floor was core >= v1.28.0 (`core.BackendTextureId` as a struct
            // field type, bgfx >= 0.15.0) and its CURATED pairing core 1.32.0.
            //
            // 0.21.0 is the first CONTRACT-v2 backend (game-owned shader
            // materials, PR #733): the specialized PixelWater contract is gone
            // and the backend names core's `shader_material` contract UNGATED
            // (no `@hasDecl` probe) and asserts `MATERIAL_CONTRACT_VERSION ==
            // 2`, so its HARD floor is core >= v2.0.0 — an older core fails to
            // compile inside the backend. This default moves TOGETHER with
            // `build.zig`'s scaffold trio (core 2.0.0 / gfx 2.0.0 / engine
            // 3.0.0): a project that adds `materials/` takes this default and
            // the generated materials module `@compileError`s on any core
            // below 2.0.0, so bumping either side alone recreates the #731
            // failure in one direction or the other. `src/init_cmd.zig`'s
            // `bgfx_core_floors` carries the 0.21.0 → 2.0.0 floor (and the
            // older ones) and its tests pin this default against the trio. A
            // project pinned to an older core that must stay there should pin
            // `.backend_package` explicitly (<= 0.20.0) rather than ride the
            // default — and cannot own materials (`material_pipeline`
            // rejects that pairing at generate time).
            //
            // 0.30.0 (the default `init` backend since 2026-09-27): bgfx
            // >= 0.26.0 switches exhaustively over core's material `Blend`
            // with a `.modulate2x` arm (`materialBlendState`), a tag only
            // core >= v2.1.0 declares, and pins core 2.1.0 in its
            // build.zig.zon — so the scaffold trio moved to core 2.1.0 /
            // engine 3.4.1 / gfx 2.2.0 in the same change, and
            // `version_floors.bgfx_core_floors` carries the 0.26.0 → 2.1.0
            // floor.
            //
            // 0.43.0 is the first labelle-bgfx that builds on Zig 0.17.1 (it
            // pins core 3.0.0, gfx 3.0.0 and zbgfx v0.13.0). This assembler
            // emits Zig 0.17 build trees only, so every default here that
            // HAS a Zig 0.17 release moved to it together with the scaffold
            // trio (core 3.0.0 / engine 5.0.0 / gfx 3.0.0): null 0.4.0, sdl
            // 0.5.0, raylib 0.4.0.
            .bgfx => .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.43.0" },
            // 0.4.0 was the first labelle-wgpu on Zig 0.17.1 (core 3.0.0, the
            // labelle-toolkit/wgpu_native_zig fork). 0.6.0 adds screenshots,
            // miniaudio output with OGG/MP3, TTF fonts and the SDL gamepad
            // source (an unset `.gamepad` resolves to `.none` for wgpu). 0.7.0
            // adds the browser build (`.wasm`, emdawnwebgpu; needs emcc >=
            // 4.0.10, i.e. the 4.0.23 emsdk pin).
            .wgpu => .{ .name = "wgpu", .repo = "github.com/labelle-toolkit/labelle-wgpu", .version = "0.7.0" },
            .null => .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.4.0" },
            .sdl => .{ .name = "sdl", .repo = "github.com/labelle-toolkit/labelle-sdl", .version = "0.5.0" },
            .raylib => .{ .name = "raylib", .repo = "github.com/labelle-toolkit/labelle-raylib", .version = "0.4.0" },
            // 0.2.1 declares the sokol callback lifecycle SHAPE in its v2
            // manifest (#461) — the assembler selects it from data instead of
            // the `cfg.backend == .sokol` enum branch.
            //
            // 0.6.0 is the LOWEST sokol release that survives labelle-core
            // v1.32.0, which appended `MaterialEffect.pixel_water`: every sokol
            // up to and including 0.5.0 switches EXHAUSTIVELY over that enum
            // with no arm for the new tag, so a project on core >= 1.32.0
            // resolving the old default fails sema with "switch must handle all
            // possibilities". 0.6.0 DECLINES the effect (no sokol water shader)
            // behind `@hasField(MaterialEffect, "pixel_water")` /
            // `@hasDecl(backend_contract, "pixel_water_fn_decl")` probes.
            //
            // No floor raise: sokol's material seam is gated on
            // `@hasDecl(core.backend_contract, "MaterialEffect")` (core >=
            // v1.25.0) and everything it needs from a LATER core carries its own
            // comptime probe, so 0.6.0 compiles against old and new core alike —
            // labelle-sokol's own examples still pin core 1.24.0.
            //
            // 0.7.0 adds only the Android launch-intent `LABELLE_*` extras
            // (labelle-sokol#26); same core/gfx pins as 0.6.x.
            //
            // 0.8.0 adopts labelle-android v0.2.0 (shared AAudio + launch
            // intent) and the `android` provider flow; its build hook links ONE
            // `labelle_android` when the project lists the `android` plugin
            // (cli#405 D11). Same core (1.32.0) / gfx (1.28.1) pins as 0.7.0,
            // so no `version_floors` entry. Needs assembler >= 0.116.1.
            //
            // NO Zig 0.17 release yet (sokol-zig's Zig 0.17 port is unmerged):
            // this default does not build under this assembler's output.
            .sokol => .{ .name = "sokol", .repo = "github.com/labelle-toolkit/labelle-sokol", .version = "0.8.0" },
        };
    }

    /// The provider package this config effectively resolves its backend from,
    /// or `null` when the backend is bundled. An explicit `.backend_package`
    /// always wins; otherwise a built-in enum tag may resolve to a provider via
    /// `builtinProvider` (the enum-as-shorthand). This is the ONE place that
    /// composes the two, so `backendName()` / `isExternal()` /
    /// `backend_registry.resolveBackendPackage` all agree on whether a backend
    /// is external and which package it is.
    pub fn effectiveBackendPackage(self: ProjectConfig) ?PluginDep {
        return self.backend_package orelse builtinProvider(self.effectiveBackend());
    }

    /// The backend a project with NO `.backend` key (and no
    /// `.backend_package`) gets: desktop + bgfx, the same default
    /// `labelle-assembler init` scaffolds. BREAKING vs. the old implicit
    /// raylib default — a project that relied on it must add
    /// `.backend = .raylib`.
    pub const default_backend: Backend = .bgfx;

    /// The enum tag this config selects. THE accessor for `.backend` —
    /// every reader goes through it:
    ///
    ///   * an explicit `.backend = .<tag>` wins;
    ///   * absent, with an explicit `.backend_package`: the tag is IGNORED
    ///     (the package names the backend, #386 Phase 5) and reads as the
    ///     legacy `.raylib` sentinel, exactly as it did before the default
    ///     moved — so a third-party provider's `effectiveGamepad` /
    ///     `isEnumTagBacked` / `material_pipeline.requireBackend` behaviour
    ///     is unchanged by the default flip;
    ///   * absent, with no package: `default_backend` (bgfx).
    pub fn effectiveBackend(self: ProjectConfig) Backend {
        if (self.backend) |b| return b;
        if (self.backend_package != null) return .raylib;
        return default_backend;
    }

    /// The canonical backend NAME as a string (e.g. "bgfx").
    ///
    /// This is the pluggable-backends seam (epic #386, Phase 5): name-layer
    /// code reads `backendName()` instead of `@tagName(self.backend)` directly,
    /// so the package-layout conventions (see `backend_registry`) are derived
    /// from a string rather than a closed enum tag. For a bundled built-in this
    /// is just the enum tag; for an external backend (explicit package OR an
    /// enum tag that resolves to a provider) it's the provider name.
    pub fn backendName(self: ProjectConfig) []const u8 {
        if (self.effectiveBackendPackage()) |bp| return bp.name;
        return @tagName(self.effectiveBackend());
    }

    /// Resolve the effective desktop gamepad source, applying the backend-aware
    /// default when `.gamepad` is ABSENT from project.labelle (assembler#533).
    ///
    /// An explicit `.gamepad` (either `.auto` or `.none`) is honored verbatim on
    /// EVERY backend — writing `.gamepad = .auto` on a bgfx or wgpu project
    /// still links SDL2. Only when the key is OMITTED does the default kick in:
    ///
    ///   - `.bgfx`, `.wgpu` → `.none`. Both are renderers whose desktop gamepad
    ///     input is the shared SDL source, so `.auto` would silently pull in
    ///     SDL2 — a heavyweight system dependency that's painful on Windows.
    ///     Such a project should build with zero system deps by default and opt
    ///     into gamepad explicitly. wgpu joined bgfx when it gained the SDL
    ///     gamepad source (labelle-wgpu#17).
    ///   - every other desktop backend (raylib/sokol/sdl/…) → `.auto`, the
    ///     historical default (unchanged).
    ///
    /// We key off the ENUM TAG, not `backendName()` (assembler#534
    /// review evaluated + rejected the name/capability alternatives):
    ///   - The tag `.bgfx` IS the canonical identity of the built-in bgfx: the
    ///     rest of the gamepad wiring (`deps_linker.stagesSdlGamepad`'s
    ///     `switch (cfg.backend)`) already keys off it, so routing this decision
    ///     through the same tag keeps the two in lockstep. A `.backend = .bgfx`
    ///     project retains that tag even when it resolves to a fetched provider
    ///     package (the enum-as-shorthand), so the tag is present on the real
    ///     production path.
    ///   - `backendName()` is NOT a reliable "is bgfx" signal: it returns the
    ///     resolved PACKAGE name, which is not guaranteed to be "bgfx" — the
    ///     in-tree v2 fixture package is literally named "bgfx_v2", and an
    ///     external bgfx could ship as "labelle-bgfx" or anything else. A string
    ///     match on "bgfx" would MISS those (wrongly re-enabling SDL).
    ///   - There is no CAPABILITY signal to key off instead: the natural
    ///     candidate `.gamepad_polling` is DECLARED by bgfx (its `.auto` gamepad
    ///     IS the shared SDL source), so it's advertised by every windowed
    ///     backend and cannot separate a renderer-only backend from an
    ///     input-capable one. Adding a dedicated "no native gamepad" capability
    ///     (and threading the resolved manifest into this pure config method) is
    ///     deliberately out of scope for this change.
    ///
    /// LIMITATION (conscious + documented): a genuine THIRD-PARTY renderer-only
    /// backend selected purely via `.backend_package` (with `.backend` left at
    /// its default) therefore falls back to `.auto`. Such a project opts out
    /// explicitly with `.gamepad = .none`.
    ///
    /// This is the SINGLE source of truth for the gamepad decision — every reader
    /// (`deps_linker.stagesSdlGamepad`, the codegen `gamepad_enabled` dep-option)
    /// routes through here so they can never disagree. Never read `.gamepad`
    /// directly.
    pub fn effectiveGamepad(self: ProjectConfig) GamepadSource {
        return self.gamepad orelse switch (self.effectiveBackend()) {
            .bgfx, .wgpu => .none,
            else => .auto,
        };
    }

    /// True when the backend resolves from a PACKAGE (external) rather than the
    /// bundled slot — either an explicit `.backend_package` or a built-in enum
    /// tag mapped to a provider via `builtinProvider` (the enum-as-shorthand).
    /// The external path is purely additive: when this is false the assembler
    /// stays on the unchanged built-in codepath (byte-identical output). The
    /// behavioral `switch (cfg.backend)` sites (built-in-specific sub-package
    /// staging / per-backend build fragments) are gated OFF when this is true —
    /// an external backend is self-contained (its own staged `build.zig.zon`
    /// declares its deps) and generates exclusively through its manifest.
    pub fn isExternal(self: ProjectConfig) bool {
        return self.effectiveBackendPackage() != null;
    }

    /// True when this backend is a built-in identified by the closed `Backend`
    /// enum tag — i.e. the resolved backend NAME equals the current enum tag's
    /// spelling. This is the enum-as-shorthand identity check (epic #386 Phase 5,
    /// #453 PR 11): it covers both a plain `.backend = .<tag>` shorthand and an
    /// explicit `.backend_package` that is a local dev-override of a built-in
    /// (e.g. `.backend = .bgfx` + `.backend_package = .{ .name = "bgfx", .. }`),
    /// because both resolve `backendName()` back to the tag spelling.
    ///
    /// It returns FALSE for a genuine THIRD-PARTY backend named only by string
    /// (`.backend_package = .{ .name = "acme_foo", .. }`), whose `cfg.backend`
    /// sits at the meaningless `.raylib` default. Such a backend must therefore
    /// route ENTIRELY through `backend_registry` + its (v2) manifest and MUST
    /// NOT reach the enum `switch (cfg.backend)` codegen — which would mis-emit
    /// raylib-shaped wiring. This is the ONE remaining place the enum tag is read
    /// as an *identity*; a non-enum name never consults it.
    pub fn isEnumTagBacked(self: ProjectConfig) bool {
        return std.mem.eql(u8, self.backendName(), @tagName(self.effectiveBackend()));
    }

    /// The unset-`.y_axis` build guard (RFC-Y-AXIS-CONVENTION Migration §,
    /// epic labelle-engine#640). During the transition release an *absent*
    /// `.y_axis` is a hard error naming BOTH choices, so no existing game
    /// silently flips upside-down when the framework default becomes `.down`.
    /// Returns the parsed convention, or an error after writing the guidance
    /// to stderr when the key is missing. Call before emitting the game config.
    pub fn requireYAxis(self: ProjectConfig) error{MissingYAxis}!YAxis {
        return self.y_axis orelse {
            const io = globalIo();
            const msg =
                "labelle-assembler: project.labelle is missing `.y_axis`: " ++
                "set `.y_axis = .up` to keep current (bottom-origin) behavior, " ++
                "or `.y_axis = .down` for the new screen-native default.\n";
            std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
            return error.MissingYAxis;
        };
    }

    /// Resolves the explicit initial prefab name, honoring the deprecated
    /// `initial_scene` legacy alias. `initial_prefab` wins when both are set.
    /// Returns null when neither is configured (caller falls back to scan order).
    pub fn resolvedInitialPrefab(self: ProjectConfig) ?[]const u8 {
        return self.initial_prefab orelse self.initial_scene;
    }

    /// Normalizes the deprecated `initial_scene` alias into `initial_prefab`.
    /// Call once right after parsing `project.labelle`. Emits a deprecation
    /// warning when the legacy field is the one providing the value.
    pub fn normalizeInitialPrefab(self: *ProjectConfig) void {
        if (self.initial_scene) |legacy| {
            if (self.initial_prefab == null) {
                std.log.warn(
                    "project.labelle: `.initial_scene` is deprecated; rename it to `.initial_prefab` (`.initial_scene` will be removed in a future release)",
                    .{},
                );
                self.initial_prefab = legacy;
            } else {
                std.log.warn(
                    "project.labelle: both `.initial_prefab` and `.initial_scene` are set; `.initial_scene` is deprecated and ignored",
                    .{},
                );
            }
            self.initial_scene = null;
        }
    }
};

test "AssetCompression.formatFor maps platforms; default is png everywhere" {
    const def = AssetCompression{};
    inline for (.{ Platform.desktop, .android, .ios, .wasm }) |p| {
        try std.testing.expectEqual(AssetFormat.png, def.formatFor(p));
    }
    const mixed = AssetCompression{ .android = .astc, .ios = .astc, .desktop = .astc, .web = .png };
    try std.testing.expectEqual(AssetFormat.astc, mixed.formatFor(.android));
    try std.testing.expectEqual(AssetFormat.astc, mixed.formatFor(.ios));
    try std.testing.expectEqual(AssetFormat.astc, mixed.formatFor(.desktop));
    try std.testing.expectEqual(AssetFormat.png, mixed.formatFor(.wasm)); // web -> wasm
}

test "PluginDep: `.params = .{ .language = … }` parses from ZON and defaults to null (#584)" {
    // The project.labelle `.plugins` entries parse through the same typed ZON
    // path `main.zig` uses; `.params` is additive — an entry that omits it
    // must land on the byte-identical `null` default.
    const alloc = std.testing.allocator;
    const src: [:0]const u8 =
        \\.{
        \\    .{ .name = "labelle-scripting", .version = "0.1.0", .params = .{ .language = "lua" } },
        \\    .{ .name = "pathfinding", .version = "4.0.1" },
        \\}
    ;
    const parsed = try zon_owned.fromSliceAlloc([]const PluginDep, alloc, src, null, .{});
    defer zon_owned.free(alloc, parsed);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);
    try std.testing.expectEqualStrings("lua", parsed[0].params.?.language.?);
    try std.testing.expect(parsed[1].params == null);
}

test "PluginDep: an EMPTY `.params` bag parses — every param stays null (#584)" {
    // `.params = .{}` is legal: the bag is present, no parameter is set. The
    // policy layer treats it exactly like an absent bag (no script language
    // declared).
    const alloc = std.testing.allocator;
    const src: [:0]const u8 =
        \\.{
        \\    .{ .name = "labelle-scripting", .version = "0.1.0", .params = .{} },
        \\}
    ;
    const parsed = try zon_owned.fromSliceAlloc([]const PluginDep, alloc, src, null, .{});
    defer zon_owned.free(alloc, parsed);
    try std.testing.expect(parsed[0].params != null);
    try std.testing.expect(parsed[0].params.?.language == null);
}

test "PluginDep: an unknown key inside `.params` is a hard parse error (#584)" {
    // BY CONSTRUCTION: the project.labelle parse uses the default
    // `ignore_unknown_fields = false`, so a key `Params` doesn't declare
    // fails the parse — nothing silently drops. Schema-declared params (a
    // plugin publishing its own accepted keys) are the plugin params
    // follow-up ticket.
    const alloc = std.testing.allocator;
    const src: [:0]const u8 =
        \\.{
        \\    .{ .name = "labelle-scripting", .version = "0.1.0", .params = .{ .lenguage = "lua" } },
        \\}
    ;
    // Diagnostics rather than `null`: (a) the parser's owned
    // unexpected-field note would leak on the null path (std.zon quirk),
    // (b) it lets us pin the diagnostic that names the stray key.
    var diag: zon_owned.Diagnostics = .{};
    defer diag.deinit(alloc);
    try std.testing.expectError(
        error.ParseZon,
        zon_owned.fromSliceAlloc([]const PluginDep, alloc, src, &diag, .{}),
    );
    const rendered = try alloc.print("{f}", .{&diag});
    defer alloc.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "unexpected field 'lenguage'") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "supported: 'language'") != null);
}

test "PluginDep.declaredLanguage: typed field, bag string, AND bag enum literal all resolve (#591 P2)" {
    const Param = @import("plugin_params.zig").Param;

    // Typed fast path (#589 in-code literals).
    const typed = PluginDep{ .name = "s", .params = .{ .language = "lua" } };
    try std.testing.expectEqualStrings("lua", typed.declaredLanguage().?);

    // Bag, legacy string spelling.
    const str_bag = [_]Param{.{ .name = "language", .value = .{ .str = "lua" } }};
    const via_str = PluginDep{ .name = "s", .params_bag = &str_bag };
    try std.testing.expectEqualStrings("lua", via_str.declaredLanguage().?);

    // Bag, ENUM-LITERAL spelling (`.language = .lua` against a schema that
    // declares `language` as an enum). The policy gate and the scripting
    // splice read this accessor BEFORE param resolution — before the fix a
    // null here silently skipped the one-language checks and the splice.
    const enum_bag = [_]Param{.{ .name = "language", .value = .{ .enum_tag = "lua" } }};
    const via_enum = PluginDep{ .name = "s", .params_bag = &enum_bag };
    try std.testing.expectEqualStrings("lua", via_enum.declaredLanguage().?);

    // A `language` of any other shape is no declaration (resolution rejects
    // it against a schema; the schema-less path errors on it loudly).
    const int_bag = [_]Param{.{ .name = "language", .value = .{ .int = 1 } }};
    const via_int = PluginDep{ .name = "s", .params_bag = &int_bag };
    try std.testing.expect(via_int.declaredLanguage() == null);

    // No params at all.
    try std.testing.expect((PluginDep{ .name = "s" }).declaredLanguage() == null);
}

test "effectiveGamepad: bgfx/wgpu default to .none, other backends to .auto, explicit honored (assembler#533)" {
    // ABSENT `.gamepad` (null): backend-aware default.
    try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{ .name = "g", .backend = .bgfx }).effectiveGamepad());
    try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{ .name = "g", .backend = .wgpu }).effectiveGamepad());
    inline for (.{ Backend.raylib, .sokol, .sdl, .null }) |b| {
        try std.testing.expectEqual(GamepadSource.auto, (ProjectConfig{ .name = "g", .backend = b }).effectiveGamepad());
    }

    // The default keys off the `.bgfx` ENUM TAG (assembler#534). A `.backend =
    // .bgfx` project keeps that tag even when the tag resolves to a fetched
    // provider package (the enum-as-shorthand) OR is pinned to a `local:`
    // dev-override whose package name differs (the in-tree fixture is named
    // "bgfx_v2") — so the tag, not the package name, is the reliable signal.
    try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{
        .name = "g",
        .backend = .bgfx,
        .backend_package = .{ .name = "bgfx_v2", .repo = "local:backends/bgfx_v2" },
    }).effectiveGamepad());
    // Same for wgpu, including a local checkout of the backend (labelle-wgpu#17).
    try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{
        .name = "g",
        .backend = .wgpu,
        .backend_package = .{ .name = "wgpu", .repo = "local:../labelle-wgpu" },
    }).effectiveGamepad());
    // Documented limitation (assembler#534): a THIRD-PARTY renderer-only backend
    // selected purely via `.backend_package`, with `.backend` left at its
    // default, falls back to `.auto` — no capability signal marks it as needing
    // SDL for gamepad (`.gamepad_polling` is declared even by bgfx). It opts out
    // with an explicit `.gamepad = .none`.
    try std.testing.expectEqual(GamepadSource.auto, (ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "acme_vulkan", .repo = "local:../v" },
    }).effectiveGamepad());
    try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{
        .name = "g",
        .backend_package = .{ .name = "acme_vulkan", .repo = "local:../v" },
        .gamepad = .none,
    }).effectiveGamepad());

    // EXPLICIT `.gamepad` is honored verbatim on EVERY backend — an explicit
    // `.auto` on bgfx still enables gamepad (opts back into SDL), and an explicit
    // `.none` on raylib still opts out.
    inline for (@typeInfo(Backend).@"enum".field_names) |f_name| {
        const tag = @field(Backend, f_name);
        try std.testing.expectEqual(GamepadSource.auto, (ProjectConfig{ .name = "g", .backend = tag, .gamepad = .auto }).effectiveGamepad());
        try std.testing.expectEqual(GamepadSource.none, (ProjectConfig{ .name = "g", .backend = tag, .gamepad = .none }).effectiveGamepad());
    }
}

test "AndroidConfig: exactly the three codegen keys parse, with their defaults (labelle-cli#405)" {
    const alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 3), @typeInfo(AndroidConfig).@"struct".field_names.len);
    const d: AndroidConfig = .{};
    try std.testing.expect(!d.immersive_mode);
    try std.testing.expect(!d.load_assets_from_apk);
    try std.testing.expectEqual(@as(u32, 34), d.target_sdk_version);

    const a = try zon_owned.fromSliceAlloc(AndroidConfig, alloc, ".{ .immersive_mode = true, .target_sdk_version = 35, .load_assets_from_apk = true }", null, .{});
    defer zon_owned.free(alloc, a);
    try std.testing.expect(a.immersive_mode);
    try std.testing.expect(a.load_assets_from_apk);
    try std.testing.expectEqual(@as(u32, 35), a.target_sdk_version);
}

test "AndroidConfig: a removed packaging key is a strict parse error (labelle-cli#405)" {
    const alloc = std.testing.allocator;
    inline for (.{ "package_name = \"com.labelle.t\"", "app_name = \"G\"", "min_sdk_version = 28", "orientation = .landscape", "debuggable = true" }) |kv| {
        var diag: zon_owned.Diagnostics = .{};
        defer diag.deinit(alloc);
        try std.testing.expectError(
            error.ParseZon,
            zon_owned.fromSliceAlloc(AndroidConfig, alloc, ".{ ." ++ kv ++ " }", &diag, .{}),
        );
    }
}
