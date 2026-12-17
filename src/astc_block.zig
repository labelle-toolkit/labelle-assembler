//! Which ASTC block size a build asks for, per atlas (labelle-assembler#984).
//!
//! `labelle astc` (labelle-cli) encodes each atlas at one block size and, from
//! labelle-cli#401 on, writes it as `<stem>.<block>.astc` (for example
//! `rooms.8x8.astc`) instead of `<stem>.astc`. The ASTC swaps in `generate`
//! (`generate_phases.swapAstcTexturePaths`,
//! `pack_resources.preferCompressedPackTextures`) need the same block size to
//! find that file, so this module repeats the CLI's rule:
//!
//!   1. an explicit `generate --astc-block <atlas>=<block>` wins;
//!   2. otherwise the atlas's own `.astc_block` pin, if the backend can upload
//!      that block size on this target;
//!   3. otherwise the target's `default_block`.
//!
//! The capabilities come from `.texture_caps.<target>.astc` in the resolved
//! backend package's manifest: `backend.manifest.v2.zon` when that file
//! declares a `.texture_caps` section, otherwise `backend.manifest.zon`
//! (labelle-assembler#992). The v2 manifest is the one `generate` builds
//! from, so a v2-only backend's declaration counts; a backend whose v2
//! manifest has no section yet (bgfx 0.59 declares it only in the legacy
//! file) keeps its legacy one. A backend that declares none gets the
//! conservative default (4x4 only), as in the CLI.
//!
//! KEEP IN STEP with the CLI copy of this rule: labelle-cli
//! `src/astc/cmd.zig` (`resourceOpts`, and the `--block` / default-block
//! selection in the `astc` command) and `src/astc/capabilities.zig`
//! (`parse`, `BackendCaps` in `src/astc/convert.zig`). If the two disagree, the
//! per-block lookup misses and the build falls back to `<stem>.astc` or the
//! PNG.

const std = @import("std");
const config = @import("config.zig");
const backend_registry = @import("backend_registry.zig");
const manifest_v2 = @import("codegen/manifest_v2.zig");

/// The legacy manifest, read when the v2 one declares no `.texture_caps`.
pub const LEGACY_MANIFEST_NAME = "backend.manifest.zon";

pub const Block = config.AstcBlockSize;

/// Block sizes a backend can upload on one target. The default value is the
/// conservative default the CLI uses for a backend that declares nothing.
pub const Caps = struct {
    blocks: std.enums.EnumSet(Block) = .initOne(.@"4x4"),
    default_block: Block = .@"4x4",

    pub fn supports(self: Caps, block: Block) bool {
        return self.blocks.contains(block);
    }
};

/// One `--astc-block <atlas>=<block>` on the `generate` command line.
pub const Override = struct {
    atlas: []const u8,
    block: Block,
};

/// Parse the value of one `--astc-block` flag (`<atlas>=<block>`). Null when
/// it has no `=`, an empty atlas name, or an unknown block size.
pub fn parseOverride(value: []const u8) ?Override {
    const eq = std.mem.lastIndexOfScalar(u8, value, '=') orelse return null;
    if (eq == 0) return null;
    const block = std.meta.stringToEnum(Block, value[eq + 1 ..]) orelse return null;
    return .{ .atlas = value[0..eq], .block = block };
}

/// What the ASTC swaps need to pick a block size for an atlas.
pub const Picker = struct {
    caps: Caps = .{},
    overrides: []const Override = &.{},

    /// The block size the build asks for for the atlas `name` with the pin
    /// `pinned` (its `.astc_block`). See the module comment for the rule.
    pub fn blockFor(self: Picker, name: []const u8, pinned: ?Block) Block {
        // The last flag for an atlas wins, as with any repeated flag.
        var i = self.overrides.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.overrides[i].atlas, name)) return self.overrides[i].block;
        }
        const pin = pinned orelse return self.caps.default_block;
        return if (self.caps.supports(pin)) pin else self.caps.default_block;
    }
};

const TargetCaps = struct {
    astc: struct {
        blocks: []const Block,
        default_block: Block,
    },
};

/// The texture section of `backend.manifest.zon`: one field per target name
/// this assembler builds (`config.Platform`). Anything else in the manifest is
/// ignored, including entries for other target names such as `.web`: the CLI
/// reads `.texture_caps.<target>` by the exact target name, and a web build's
/// target name is `wasm`, so reading `.web` here would disagree with it.
const ManifestSlice = struct {
    texture_caps: ?struct {
        desktop: ?TargetCaps = null,
        android: ?TargetCaps = null,
        wasm: ?TargetCaps = null,
    } = null,
};

/// Read `target`'s ASTC capabilities from the text of a `backend.manifest.zon`.
/// A manifest without `.texture_caps`, or without an entry for `target`, gives
/// the conservative default. `error.InvalidTextureCapabilities` when the
/// section does not parse, repeats a block size, or names a default block
/// the target cannot upload (the CLI refuses the same manifests).
pub fn parseCaps(gpa: std.mem.Allocator, source: [:0]const u8, target: config.Platform) !Caps {
    return try parseDeclaredCaps(gpa, source, target) orelse .{};
}

/// `parseCaps`, but null when the manifest has no `.texture_caps` section at
/// all, which is what decides between the v2 and the legacy file. A section
/// without an entry for `target` is the default, not null: the backend
/// declared its capabilities, and this target has none.
pub fn parseDeclaredCaps(gpa: std.mem.Allocator, source: [:0]const u8, target: config.Platform) !?Caps {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const parsed = std.zon.parse.fromSlice(ManifestSlice, .{
        .gpa = gpa,
        .arena = arena.allocator(),
        .source = source,
        .diagnostics = &diag,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.InvalidTextureCapabilities,
    };
    const all = parsed.texture_caps orelse return null;
    const entry = switch (target) {
        .desktop => all.desktop,
        .android => all.android,
        .wasm => all.wasm,
    } orelse return .{};
    var caps: Caps = .{ .blocks = .empty, .default_block = entry.astc.default_block };
    for (entry.astc.blocks) |b| {
        if (caps.blocks.contains(b)) return error.InvalidTextureCapabilities;
        caps.blocks.insert(b);
    }
    if (!caps.supports(caps.default_block)) return error.InvalidTextureCapabilities;
    return caps;
}

/// The capabilities of the project's resolved backend on `cfg.platform`:
/// from `backend.manifest.v2.zon` when it declares `.texture_caps`, else from
/// `backend.manifest.zon` (see the module comment). A backend package that
/// cannot be resolved, or declares no `.texture_caps` in either file, gives
/// the conservative default. An invalid section in the selected file is
/// reported and also gives the default (never the other file's): the swaps
/// then still fall back to `<stem>.astc` and the PNG.
pub fn loadCaps(gpa: std.mem.Allocator, cfg: config.ProjectConfig, project_dir: []const u8) !Caps {
    const pkg_dir = backend_registry.resolveBackendPackage(gpa, cfg, project_dir) catch return .{};
    defer gpa.free(pkg_dir);
    for ([_][]const u8{ manifest_v2.V2_MANIFEST_NAME, LEGACY_MANIFEST_NAME }) |name| {
        if (try loadDeclaredCaps(gpa, pkg_dir, name, cfg.platform)) |caps| return caps;
    }
    return .{};
}

/// The caps one manifest file declares; null when the file is missing,
/// unreadable or has no `.texture_caps` section (so the next file is tried).
fn loadDeclaredCaps(gpa: std.mem.Allocator, pkg_dir: []const u8, name: []const u8, target: config.Platform) !?Caps {
    const path = try std.fs.path.join(gpa, &.{ pkg_dir, name });
    defer gpa.free(path);
    const raw = std.Io.Dir.cwd().readFileAlloc(config.globalIo(), path, gpa, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return null,
        else => {
            std.log.warn("labelle-assembler: cannot read '{s}' ({s}); not using its ASTC capabilities", .{ path, @errorName(err) });
            return null;
        },
    };
    defer gpa.free(raw);
    const source = try gpa.dupeSentinel(u8, raw, 0);
    defer gpa.free(source);
    return parseDeclaredCaps(gpa, source, target) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidTextureCapabilities => {
            std.log.warn("labelle-assembler: invalid .texture_caps in '{s}'; looking for ASTC files at the 4x4 default", .{path});
            return Caps{};
        },
    };
}

/// Warn once for each `--astc-block` override whose atlas name matches no
/// atlas in `lists` (the game's resources, then each pack's own): a typo
/// would otherwise be ignored without a word.
pub fn warnUnmatchedOverrides(overrides: []const Override, lists: []const []const config.ResourceDef) void {
    for (overrides, 0..) |o, i| {
        // Report a name once, even when it is passed twice.
        const seen = for (overrides[0..i]) |prev| {
            if (std.mem.eql(u8, prev.atlas, o.atlas)) break true;
        } else false;
        if (seen) continue;
        if (!namesAnAtlas(o.atlas, lists)) {
            std.log.warn("labelle-assembler: --astc-block {s}={s}: the project has no atlas named '{s}'", .{ o.atlas, @tagName(o.block), o.atlas });
        }
    }
}

fn namesAnAtlas(name: []const u8, lists: []const []const config.ResourceDef) bool {
    for (lists) |list| {
        for (list) |res| {
            if (res.kind() == .atlas and std.mem.eql(u8, res.name, name)) return true;
        }
    }
    return false;
}

/// The texture path that `labelle astc` writes for `stem` at `block`:
/// `<stem>.<block>.astc`. Caller owns the result.
pub fn perBlockPath(gpa: std.mem.Allocator, stem: []const u8, block: Block) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ stem, ".", @tagName(block), ".astc" });
}

/// The `.astc` file `labelle astc` wrote for the texture `<stem>.png` under
/// `base_dir`: `<stem>.<block>.astc` if it exists, else `<stem>.astc` if that
/// exists (labelle-assembler#984), else null. Returns the path relative to
/// `base_dir`; the caller owns it.
pub fn findSibling(
    allocator: std.mem.Allocator,
    io: std.Io,
    base_dir: []const u8,
    stem: []const u8,
    block: Block,
) !?[]const u8 {
    {
        const per_block = try perBlockPath(allocator, stem, block);
        errdefer allocator.free(per_block);
        if (try existsUnder(allocator, io, base_dir, per_block)) return per_block;
        allocator.free(per_block);
    }
    const legacy = try std.mem.concat(allocator, u8, &.{ stem, ".astc" });
    errdefer allocator.free(legacy);
    if (try existsUnder(allocator, io, base_dir, legacy)) return legacy;
    allocator.free(legacy);
    return null;
}

fn existsUnder(allocator: std.mem.Allocator, io: std.Io, base_dir: []const u8, rel: []const u8) !bool {
    const abs = try std.fs.path.join(allocator, &.{ base_dir, rel });
    defer allocator.free(abs);
    std.Io.Dir.cwd().access(io, abs, .{}) catch return false;
    return true;
}

const testing = std.testing;

const bgfx_like =
    \\.{
    \\    .id = "labelle.bgfx",
    \\    .texture_caps = .{
    \\        .desktop = .{ .astc = .{ .blocks = .{ .@"4x4", .@"8x8" }, .default_block = .@"8x8" }, .fallback = .none },
    \\        .android = .{ .astc = .{ .blocks = .{ .@"4x4", .@"6x6" }, .default_block = .@"6x6" }, .fallback = .none },
    \\        .web = .{ .astc = .{ .blocks = .{ .@"4x4", .@"8x8", .@"12x12" }, .default_block = .@"12x12" }, .fallback = .png },
    \\    },
    \\    .material_effects = .{ .flash, .outline },
    \\}
;

test "parseCaps: reads the entry for the target, ignoring the rest of the manifest" {
    const desktop = try parseCaps(testing.allocator, bgfx_like, .desktop);
    try testing.expectEqual(Block.@"8x8", desktop.default_block);
    try testing.expect(desktop.supports(.@"4x4") and desktop.supports(.@"8x8"));
    try testing.expect(!desktop.supports(.@"6x6"));

    const android = try parseCaps(testing.allocator, bgfx_like, .android);
    try testing.expectEqual(Block.@"6x6", android.default_block);
}

test "parseCaps: no texture_caps, or no entry for the target, is the 4x4 default" {
    const none = try parseCaps(testing.allocator, ".{ .id = \"x\" }", .desktop);
    try testing.expectEqual(Block.@"4x4", none.default_block);
    try testing.expect(none.supports(.@"4x4") and !none.supports(.@"8x8"));

    // `bgfx_like` has no `.wasm` entry. Its `.web` entry is not the wasm
    // target's (the CLI does not read it either), so wasm gets the default.
    const no_wasm = try parseCaps(testing.allocator, bgfx_like, .wasm);
    try testing.expectEqual(Block.@"4x4", no_wasm.default_block);
    try testing.expect(!no_wasm.supports(.@"8x8"));
}

test "parseCaps: refuses a repeated block or an unsupported default" {
    try testing.expectError(error.InvalidTextureCapabilities, parseCaps(testing.allocator,
        \\.{ .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{ .@"4x4", .@"4x4" }, .default_block = .@"4x4" } } } }
    , .desktop));
    try testing.expectError(error.InvalidTextureCapabilities, parseCaps(testing.allocator,
        \\.{ .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{.@"4x4"}, .default_block = .@"8x8" } } } }
    , .desktop));
    try testing.expectError(error.InvalidTextureCapabilities, parseCaps(testing.allocator,
        \\.{ .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{.@"3x3"}, .default_block = .@"3x3" } } } }
    , .desktop));
}

test "Picker.blockFor: supported pin, unsupported pin, no pin, override" {
    const caps = try parseCaps(testing.allocator, bgfx_like, .desktop);
    const plain: Picker = .{ .caps = caps };
    try testing.expectEqual(Block.@"4x4", plain.blockFor("ui", .@"4x4"));
    // The CLI warns and encodes an unsupported pin at the default.
    try testing.expectEqual(Block.@"8x8", plain.blockFor("ui", .@"6x6"));
    try testing.expectEqual(Block.@"8x8", plain.blockFor("ui", null));

    const overrides = [_]Override{
        .{ .atlas = "ui", .block = .@"12x12" },
        .{ .atlas = "ui", .block = .@"5x5" },
    };
    const with: Picker = .{ .caps = caps, .overrides = &overrides };
    // An override wins over the pin and the caps; the last one for an atlas wins.
    try testing.expectEqual(Block.@"5x5", with.blockFor("ui", .@"4x4"));
    try testing.expectEqual(Block.@"4x4", with.blockFor("rooms", .@"4x4"));
}

test "parseOverride" {
    const o = parseOverride("rooms=8x8").?;
    try testing.expectEqualStrings("rooms", o.atlas);
    try testing.expectEqual(Block.@"8x8", o.block);
    // A name may itself contain `=`; the block is after the last one.
    try testing.expectEqualStrings("a=b", parseOverride("a=b=4x4").?.atlas);
    try testing.expect(parseOverride("rooms") == null);
    try testing.expect(parseOverride("=8x8") == null);
    try testing.expect(parseOverride("rooms=7x7") == null);
    try testing.expect(parseOverride("rooms=") == null);
}

test "namesAnAtlas: game and pack atlases by their own name, not images" {
    const game = [_]config.ResourceDef{
        .{ .name = "rooms", .json = "assets/rooms.json", .texture = "assets/rooms.png" },
        .{ .name = "logo", .image = "assets/logo.png" },
    };
    const pack = [_]config.ResourceDef{.{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" }};
    const lists = [_][]const config.ResourceDef{ &game, &pack };
    try testing.expect(namesAnAtlas("rooms", &lists));
    try testing.expect(namesAnAtlas("tiles", &lists));
    try testing.expect(!namesAnAtlas("logo", &lists));
    try testing.expect(!namesAnAtlas("romos", &lists));
}

test "loadCaps: reads the resolved local backend package, and falls back on a missing or invalid manifest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "game");
    try tmp.dir.createDirPath(testing.io, "backend");
    const game_dir = try tmp.dir.realPathFileAlloc(testing.io, "game", testing.allocator);
    defer testing.allocator.free(game_dir);
    const cfg: config.ProjectConfig = .{
        .name = "g",
        .platform = .desktop,
        .backend_package = .{ .name = "acme", .repo = "local:../backend" },
    };

    // No manifest: the default.
    try testing.expectEqual(Block.@"4x4", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.zon", .data = bgfx_like });
    const caps = try loadCaps(testing.allocator, cfg, game_dir);
    try testing.expectEqual(Block.@"8x8", caps.default_block);
    try testing.expect(caps.supports(.@"4x4"));

    var android = cfg;
    android.platform = .android;
    try testing.expectEqual(Block.@"6x6", (try loadCaps(testing.allocator, android, game_dir)).default_block);

    // An invalid section is reported (a warning) and gives the default.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.zon", .data =
        \\.{ .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{.@"4x4"}, .default_block = .@"8x8" } } } }
    });
    try testing.expectEqual(Block.@"4x4", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);
}

test "loadCaps: the v2 manifest's .texture_caps win, else the legacy file's (#992)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "game");
    try tmp.dir.createDirPath(testing.io, "backend");
    const game_dir = try tmp.dir.realPathFileAlloc(testing.io, "game", testing.allocator);
    defer testing.allocator.free(game_dir);
    const cfg: config.ProjectConfig = .{
        .name = "g",
        .platform = .desktop,
        .backend_package = .{ .name = "acme", .repo = "local:../backend" },
    };
    const v2_caps =
        \\.{ .id = "acme", .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{ .@"4x4", .@"6x6" }, .default_block = .@"6x6" } } } }
    ;

    // A v2-only backend: its declaration counts.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.v2.zon", .data = v2_caps });
    try testing.expectEqual(Block.@"6x6", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);

    // Both files declare: the v2 one wins.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.zon", .data = bgfx_like });
    try testing.expectEqual(Block.@"6x6", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);

    // A v2 manifest without the section (bgfx 0.59): the legacy file's.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.v2.zon", .data = ".{ .id = \"acme\" }" });
    try testing.expectEqual(Block.@"8x8", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);

    // A v2 section with no entry for this target is the default, not the
    // legacy file's entry: the backend declared its capabilities.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.v2.zon", .data =
        \\.{ .texture_caps = .{ .android = .{ .astc = .{ .blocks = .{.@"4x4"}, .default_block = .@"4x4" } } } }
    });
    try testing.expectEqual(Block.@"4x4", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);

    // An invalid v2 section is the default too, never the legacy file's.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "backend/backend.manifest.v2.zon", .data =
        \\.{ .texture_caps = .{ .desktop = .{ .astc = .{ .blocks = .{.@"4x4"}, .default_block = .@"8x8" } } } }
    });
    try testing.expectEqual(Block.@"4x4", (try loadCaps(testing.allocator, cfg, game_dir)).default_block);
}

test "perBlockPath" {
    const p = try perBlockPath(testing.allocator, "assets/rooms", .@"10x10");
    defer testing.allocator.free(p);
    try testing.expectEqualStrings("assets/rooms.10x10.astc", p);
}
