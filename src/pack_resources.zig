//! Asset-Plugins Phase 1 (labelle-toolkit/labelle-engine#725,
//! RFC-ASSET-PLUGINS.md rev 4) — pack-shipped assets end to end.
//!
//! A pack may now declare `.resources` in its `pack.labelle` (same
//! `ResourceDef` shape as `project.labelle`). This module carries the three
//! interlocking Phase-1 tickets:
//!
//!   - **#573 merge.** `mergePackResources` folds each pack's declared
//!     resources into the game's resource list, namespaced `<pack>__<name>`
//!     and repathed into the copied `packs/<pack>/…` dir, so the existing
//!     resource codegen (`resource_loader`, `asset_wiring`, `scene_manifests`)
//!     consumes them **unchanged**.
//!   - **#574 namespacing.** `processPackAssets` copies a pack's `assets/`
//!     into the target with its atlas JSON frame keys namespaced to
//!     `<pack>/<frame>` (path-like, matches the existing `cloud_day/…` idiom).
//!     The `sprite_name` references in the pack's own `.jsonc` prefabs are
//!     namespaced to match by `scanPack` when it stages them (#800); any other
//!     prefab is rewritten here. Global `findSprite` then cannot collide across
//!     packs, with zero engine changes.
//!   - **#575 validation.** After the rewrite, every `sprite_name` in a pack's
//!     prefabs must resolve to a frame in (its own shipped atlases) ∪ (atlases
//!     named in `depends_on_resources`) — a miss is a generate-time error with
//!     the offending file:line, killing the silent-runtime-blank. Scene
//!     auto-wiring (`autoWireScenes`) adds a pack's non-lazy resources to any
//!     scene that instantiates one of its prefabs.
//!
//! **Byte-identity:** every entry point is additive and no-ops when no pack
//! declares `.resources` — a project with only code packs (or no packs) gets
//! output identical to before this ticket.

const std = @import("std");
const config = @import("config.zig");
const scanner = @import("scanner.zig");
const write_if_changed = @import("write_if_changed.zig");
const cache = @import("cache.zig");
const scene_manifest = @import("scene_manifest.zig");
const scene_name_lint = @import("scene_name_lint.zig");
const generate_phases = @import("root/generate_phases.zig");
const astc_block = @import("astc_block.zig");

const ResourceDef = config.ResourceDef;
const PackEntry = generate_phases.PackEntry;

// ── #573: resource merge ────────────────────────────────────────────

/// Result of `mergePackResources`: the merged resource slice plus the arena
/// that backs every string it (and the namespaced entries) point at. The
/// caller keeps `arena` alive for as long as `resources` is read, then calls
/// `deinit`.
pub const Merged = struct {
    resources: []ResourceDef,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Merged) void {
        self.arena.deinit();
    }
};

/// Fold every pack's declared `.resources` into `game_resources`, namespaced
/// `<pack>__<name>` and repathed into the copied `packs/<pack>/…` dir
/// (labelle-assembler#573). Game resources are copied verbatim and come FIRST,
/// so with no pack resources the merged list is byte-identical to the input
/// (the additive contract). Pack resources follow in `pack_entries` order.
///
/// Repathing: a pack resource `.json = "assets/tiles.json"` becomes
/// `packs/<pack>/assets/tiles.json` — a target-relative `@embedFile` path
/// pointing at the dir `processPackAssets` copies the pack's `assets/` into.
/// The lazy flag / font params ride through unchanged.
pub fn mergePackResources(
    parent_allocator: std.mem.Allocator,
    game_resources: []const ResourceDef,
    pack_entries: []const PackEntry,
) !Merged {
    var arena = std.heap.ArenaAllocator.init(parent_allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(ResourceDef) = .empty;
    // Game resources first, verbatim (strings still owned by the caller; they
    // outlive the merged view, which is only read during the same generate()).
    try out.appendSlice(a, game_resources);

    for (pack_entries) |e| {
        for (e.manifest.resources) |res| {
            try out.append(a, .{
                .name = try a.print("{s}__{s}", .{ e.plugin.name, res.name }),
                .json = try repath(a, e.plugin.name, res.json),
                .texture = try repath(a, e.plugin.name, res.texture),
                // Loose-image resources (#675) repath like every other
                // asset path — a pack shipping `.image = "assets/ui.png"`
                // becomes `packs/<pack>/assets/ui.png`.
                .image = try repath(a, e.plugin.name, res.image),
                // `.grid` (#675) rides through UNEXPANDED and un-repathed:
                // `expandGridResources` runs over the game's own resources,
                // before this merge and against `game_dir`, so a pack grid has
                // no expansion pass. Carrying the field (rather than dropping
                // it) is what lets `validateResources` refuse it by name —
                // dropped, it would emit as a frameless loose image.
                .grid = res.grid,
                .sound = try repath(a, e.plugin.name, res.sound),
                .font = try repath(a, e.plugin.name, res.font),
                .font_params = res.font_params,
                .lazy = res.lazy,
            });
        }
    }

    return .{ .resources = try out.toOwnedSlice(a), .arena = arena };
}

/// Repath a pack-relative asset path to its copied target-relative location.
/// Empty stays empty (an unset field on a non-atlas resource). Always uses
/// `/` — the separator the generated `@embedFile` paths use.
fn repath(a: std.mem.Allocator, pack_name: []const u8, path: []const u8) ![]const u8 {
    if (path.len == 0) return "";
    return a.print("packs/{s}/{s}", .{ pack_name, path });
}

/// Prefer pre-converted texture siblings for the PACK half of a merged
/// resource list (labelle-cli#315 — compression parity for pack atlases).
///
/// The game-resource swaps (`swapAstcTexturePaths`/`swapRgbaTexturePaths`)
/// probe rel-paths against `game_dir`, which is WRONG for pack resources:
/// their repathed `packs/<pack>/…` target layout only coincides with the
/// source tree for in-tree `@packs/` dirs — `@libs/…`, `local:…` and cached
/// external packs live elsewhere. Probe each pack's true SOURCE dir instead
/// (`resolveSrcDir`, the same resolution `processPackAssets` copies assets
/// from), so every pack kind gets the same treatment. `.astc` wins over
/// `.rgba` when compression is enabled (the same order as the game swaps);
/// a found sibling rides into the target with the wholesale `assets/` copy
/// (or, for a texture outside `assets/`, with `processOnePack`'s copy of the
/// pack's other declared files, #888), so the rewritten `@embedFile` path
/// always resolves.
///
/// Walks `pack_entries` in the same order `mergePackResources` appended them,
/// starting at `game_resource_count` — the pack half of `merged.resources`.
/// Rewritten paths are allocated in the merged arena (same lifetime as the
/// paths they replace). No-op when no sibling exists: the resource keeps its
/// `.png` (the additive fallback contract).
///
/// `astc` is null when the target does not use ASTC. Otherwise it picks the
/// block size for each atlas (by the atlas's own name in the pack manifest),
/// and the `.astc` sibling is `<stem>.<block>.astc`, else `<stem>.astc`
/// (`astc_block.findSibling`, labelle-assembler#984).
///
/// `png_fallback` (true only for a `.wasm` target, labelle-bgfx#134): an
/// `.astc` swap also records the repathed source `.png` in
/// `texture_fallback`, so the generated code can pick the PNG on a browser
/// whose GPU cannot sample ASTC. Both files ride the wholesale `assets/` copy.
pub fn preferCompressedPackTextures(
    parent_allocator: std.mem.Allocator,
    io: std.Io,
    merged: *Merged,
    game_resource_count: usize,
    pack_entries: []const PackEntry,
    game_dir: []const u8,
    astc: ?astc_block.Picker,
    png_fallback: bool,
) !void {
    const a = merged.arena.allocator();
    var idx: usize = game_resource_count;
    for (pack_entries) |e| {
        if (e.manifest.resources.len == 0) continue;
        const src_dir = try e.resolveSrcDir(parent_allocator, game_dir);
        defer parent_allocator.free(src_dir);
        for (e.manifest.resources) |res| {
            defer idx += 1;
            // Case-INSENSITIVE, like the game swap (`swapAstcTexturePaths`):
            // `assets/tiles.PNG` is an accepted image spelling everywhere else.
            if (res.texture.len == 0 or !std.ascii.endsWithIgnoreCase(res.texture, ".png")) continue;
            const stem = res.texture[0 .. res.texture.len - 4];
            if (astc) |picker| {
                if (try astc_block.findSibling(parent_allocator, io, src_dir, stem, picker.blockFor(res.name, res.astc_block))) |astc_rel| {
                    defer parent_allocator.free(astc_rel);
                    if (png_fallback) merged.resources[idx].texture_fallback = merged.resources[idx].texture;
                    merged.resources[idx].texture = try repath(a, e.plugin.name, astc_rel);
                    continue;
                }
            }
            const rgba_rel = try std.mem.concat(parent_allocator, u8, &.{ stem, ".rgba" });
            defer parent_allocator.free(rgba_rel);
            const abs = try std.fs.path.join(parent_allocator, &.{ src_dir, rgba_rel });
            defer parent_allocator.free(abs);
            std.Io.Dir.cwd().access(io, abs, .{}) catch continue;
            merged.resources[idx].texture = try repath(a, e.plugin.name, rgba_rel);
        }
    }
}

// ── #574 + #575: copy, namespace, validate ──────────────────────────

/// Generate-time errors this module can raise (in addition to allocation /
/// filesystem errors that flow through the inferred error sets):
///   - `error.DanglingSpriteRef` — a `sprite_name` in a pack prefab resolves
///     to no frame in the pack's own atlases nor any `depends_on_resources`
///     atlas (#575).
///   - `error.UnknownResourceDependency` — a `depends_on_resources` entry
///     names a resource absent from the merged resource list (#575).
///   - `error.MissingPackAtlas` — an atlas the pack declares in `.resources`
///     has its JSON or its texture missing or unreadable at the pack source
///     (#874, #882, #885).
///   - `error.MissingPackResource` — a loose `.image`, `.sound` or `.font`
///     the pack declares in `.resources` is missing or unusable at the pack
///     source (#886).
///   - `error.PackResourceEscapesPack` — a path the pack declares in
///     `.resources` (atlas `.json`/`.texture`, loose `.image`/`.sound`/`.font`)
///     climbs out of the pack (`..`) or is absolute (#974).
///
/// Copy each pack's `assets/` into the target with its atlas frame keys
/// namespaced (#574), namespace the `sprite_name` refs of any own prefab
/// `scanPack` did not stage, then validate every sprite ref resolves (#575).
/// No-op for a pack with no `.resources`.
///
/// Runs at the same copy stage `scanPack` used (after the pack's convention
/// dirs are copied), so the pack prefabs it rewrites already live under
/// `<target>/packs/<pack>/prefabs/`. `merged` is read to resolve a
/// `depends_on_resources` atlas name to the JSON the game/other pack shipped.
/// `game_dir` is the project root, used to resolve each pack's source dir the
/// same way `loadPackScans` does.
pub fn processPackAssets(
    allocator: std.mem.Allocator,
    pack_entries: []const PackEntry,
    merged: []const ResourceDef,
    game_dir: []const u8,
    target_dir: []const u8,
) !void {
    for (pack_entries) |e| {
        if (e.manifest.resources.len == 0 and e.manifest.depends_on_resources.len == 0) continue;
        // A nested pack / plugin-level resource unit (Phase 2, #576) carries an
        // already-resolved `src_dir`; a game-local pack resolves by name.
        //
        // Propagate a resolution failure rather than `catch continue`-skipping
        // it: every entry that reaches here DECLARES `.resources` /
        // `.depends_on_resources`, so failing to resolve its source dir (OOM, a
        // broken package cache, or a declared-but-missing bundled pack) means
        // its assets would silently vanish from the build — a blank-sprite
        // runtime bug. Surface it as a clear generate-time error instead.
        const pack_src_dir = try e.resolveSrcDir(allocator, game_dir);
        defer allocator.free(pack_src_dir);
        try processOnePack(allocator, e, merged, pack_src_dir, target_dir);
    }
}

/// Process one pack's assets against an already-resolved source dir. Split
/// from `processPackAssets` so tests can drive a hand-built `PackEntry` +
/// pack src dir without the cache-resolution round trip.
pub fn processOnePack(
    allocator: std.mem.Allocator,
    entry: PackEntry,
    merged: []const ResourceDef,
    pack_src_dir: []const u8,
    target_dir: []const u8,
) !void {
    const pack_name = entry.plugin.name;
    const dst_base = try std.fs.path.join(allocator, &.{ target_dir, "packs", pack_name });
    defer allocator.free(dst_base);

    // 0. Every declared path must stay inside the pack (#974). One that
    //    climbs out (`../shared.png`, `..\shared.png`) or is absolute would
    //    pass the source check below if the file exists, yet it is never
    //    shipped: `mergePackResources` repaths it to `packs/<pack>/../x`,
    //    which is another pack's target dir, and the asset copy refuses it
    //    (#888). Refuse it here, before this pass writes anything.
    for (entry.manifest.resources) |res| {
        const fields = [_]struct { []const u8, []const u8 }{
            .{ "atlas JSON", res.json }, .{ "atlas texture", res.texture },
            .{ "image", res.image },     .{ "sound", res.sound },
            .{ "font", res.font },
        };
        for (fields) |f| {
            const what, const path = f;
            if (path.len == 0 or staysInsidePack(path)) continue;
            std.debug.print(
                "labelle-assembler: pack '{s}' declares resource \"{s}\" with {s} path \"{s}\", which leaves the pack: a pack resource must be a relative path inside the pack, with no \"..\" and no drive or absolute root.\n",
                .{ pack_name, res.name, what, path },
            );
            return error.PackResourceEscapesPack;
        }
    }
    // 1. Build each own atlas JSON readable at the SOURCE (under `assets/`
    //    or not) in its FINAL form: frame keys namespaced to `<pack>/<frame>`.
    //    The asset copy below leaves the `assets/` ones out and every staged
    //    atlas is written once, only when the staged bytes differ — copying
    //    the source and rewriting the copy after would move their mtime on
    //    every generate (#800). Neither the source pack tree nor an existing
    //    target copy is ever read back and namespaced in place: that compounds
    //    (`terrain/terrain/…`) on every generate (#863). A declared atlas
    //    unreadable at the source is a generate error, raised before anything
    //    is written to the target: skipping it would let a `<pack>/x` ref to it
    //    validate against a bare `x` in another own atlas (#874), and the
    //    merged resource list would still ship a stale target copy (#882).
    //    The same holds for the atlas's texture: the asset copy only copies
    //    what exists and never prunes the target, so a texture gone from the
    //    source would still be served from an older generate's copy (#885).
    //    A declared loose `.image`, `.sound` or `.font` gone from the source
    //    is refused the same way, for the same reason (#886).
    for (entry.manifest.resources) |res| {
        const kind_name, const path = switch (res.kind()) {
            .image => .{ "image", res.image },
            .sound => .{ "sound", res.sound },
            .font => .{ "font", res.font },
            .atlas, .invalid => continue,
        };
        if (try checkSourceFile(allocator, pack_src_dir, path)) |err| {
            var buf: [64]u8 = undefined;
            std.debug.print(
                "labelle-assembler: pack '{s}' declares {s} resource \"{s}\" but its file \"{s}\" is {s} at the pack source ({s}).\n",
                .{ pack_name, kind_name, res.name, path, sourceErrorReason(&buf, err), pack_src_dir },
            );
            return error.MissingPackResource;
        }
    }
    var own_frames: std.ArrayList([]const u8) = .empty;
    defer {
        for (own_frames.items) |f| allocator.free(f);
        own_frames.deinit(allocator);
    }
    var staged: std.ArrayList(StagedAtlas) = .empty;
    defer {
        for (staged.items) |st| allocator.free(st.bytes);
        staged.deinit(allocator);
    }
    var skip: std.ArrayList([]const u8) = .empty;
    defer {
        for (skip.items) |r| allocator.free(r);
        skip.deinit(allocator);
    }
    for (entry.manifest.resources) |res| {
        if (res.kind() != .atlas) continue;
        // Null for an atlas outside `assets/`: staged all the same, but the
        // asset copy never walks it, so there is nothing to skip. An
        // `assets/` atlas is skipped BEFORE the source read: one that exists
        // but is unreadable here (too large, …) must not be streamed raw,
        // un-namespaced, over its target copy by the asset copy (#863).
        if (try sourceAtlasRel(allocator, res)) |rel| {
            errdefer allocator.free(rel);
            try skip.append(allocator, rel);
        }
        const src_bytes = switch (try readSourceAtlasDetailed(allocator, pack_src_dir, res.json)) {
            .bytes => |b| b,
            .failed => |err| {
                var buf: [64]u8 = undefined;
                std.debug.print(
                    "labelle-assembler: pack '{s}' declares atlas resource \"{s}\" but its JSON \"{s}\" is {s} at the pack source ({s}).\n",
                    .{ pack_name, res.name, res.json, sourceErrorReason(&buf, err), pack_src_dir },
                );
                return error.MissingPackAtlas;
            },
        };
        defer allocator.free(src_bytes);
        if (try checkSourceFile(allocator, pack_src_dir, res.texture)) |err| {
            var buf: [64]u8 = undefined;
            std.debug.print(
                "labelle-assembler: pack '{s}' declares atlas resource \"{s}\" but its texture \"{s}\" is {s} at the pack source ({s}).\n",
                .{ pack_name, res.name, res.texture, sourceErrorReason(&buf, err), pack_src_dir },
            );
            return error.MissingPackAtlas;
        }
        const frames = try collectAtlasFramesFromBytes(allocator, src_bytes);
        defer {
            for (frames) |f| allocator.free(f);
            allocator.free(frames);
        }
        for (frames) |f| {
            const dup = try allocator.dupe(u8, f);
            errdefer allocator.free(dup);
            try own_frames.append(allocator, dup);
        }
        const final = try namespaceAtlasFrameKeys(allocator, src_bytes, pack_name, frames);
        errdefer allocator.free(final);
        try staged.append(allocator, .{ .json = res.json, .bytes = final });
    }

    // 2. Copy the rest of the pack's shipped `assets/` into the target, then
    //    write the staged atlases over it. A declared file outside `assets/`
    //    (an atlas texture, its `.astc`/`.rgba` sibling, or a loose image,
    //    sound or font) is not in that walk, yet `mergePackResources` repaths
    //    it to `packs/<pack>/<path>` all the same: copy each one there (#888).
    if (entry.manifest.resources.len > 0) {
        try scanner.copyDirRecursiveSkip(allocator, pack_src_dir, dst_base, "assets", skip.items);
        try copyOwnFilesOutsideAssets(allocator, entry.manifest.resources, pack_src_dir, dst_base);
    }
    {
        const io = config.globalIo();
        const cwd = std.Io.Dir.cwd();
        for (staged.items) |st| {
            const json_path = try std.fs.path.join(allocator, &.{ dst_base, st.json });
            defer allocator.free(json_path);
            if (std.fs.path.dirname(json_path)) |parent| try cwd.createDirPath(io, parent);
            _ = try write_if_changed.writeIfChanged(io, cwd, json_path, st.bytes);
        }
    }

    // 3. Resolve `depends_on_resources` — each must exist in the merged list;
    //    collect the bare frames those atlases provide so a pack that overlays
    //    game art validates.
    var dep_frames: std.ArrayList([]const u8) = .empty;
    defer {
        for (dep_frames.items) |f| allocator.free(f);
        dep_frames.deinit(allocator);
    }
    for (entry.manifest.depends_on_resources) |dep| {
        const found = findResource(merged, dep) orelse {
            std.debug.print(
                "labelle-assembler: pack '{s}' declares depends_on_resources \"{s}\" but no such resource is declared by the game or any pack.\n",
                .{ pack_name, dep },
            );
            return error.UnknownResourceDependency;
        };
        if (found.kind() != .atlas) continue;
        const json_path = try std.fs.path.join(allocator, &.{ target_dir, found.json });
        defer allocator.free(json_path);
        const frames = collectAtlasFrames(allocator, json_path) catch continue;
        defer {
            for (frames) |f| allocator.free(f);
            allocator.free(frames);
        }
        for (frames) |f| {
            const dup = try allocator.dupe(u8, f);
            errdefer allocator.free(dup);
            try dep_frames.append(allocator, dup);
        }
    }

    // 4. Validate each of the pack's OWN prefabs. `scanPack` already staged
    //    them with the sprite refs namespaced (from `collectSourceFrames`), so
    //    a staged prefab is NOT namespaced again with those frames — a pack
    //    shipping both `a.png` and `terrain/a.png` would turn the staged
    //    `terrain/a.png` into `terrain/terrain/a.png`. A staged ref to a frame
    //    the scan could not see (an atlas missing at the source) fails
    //    validation (`processOnePack` refuses such an atlas before this point
    //    anyway, #874); any other prefab (a `.json`, one with no source) is
    //    rewritten with every frame.
    try processPackPrefabs(allocator, dst_base, pack_src_dir, pack_name, .{
        .own = own_frames.items,
        .dep = dep_frames.items,
    });
}

/// Copy every file a pack declares OUTSIDE its `assets/` dir into the target
/// at the path `mergePackResources` repaths it to (`<dst_base>/<path>`):
/// an atlas's texture plus any `.astc`/`.rgba` sibling of a `.png` texture
/// (`preferCompressedPackTextures` may point the resource at one), and a loose
/// `.image`, `.sound` or `.font` (#888). Files under `assets/` ride the
/// wholesale copy and are left alone; the atlas JSON itself is staged by
/// `processOnePack`. A copy that is already current is not rewritten (#674).
/// The declared files were checked at the source in step 1; a missing sibling
/// is simply skipped.
fn copyOwnFilesOutsideAssets(
    allocator: std.mem.Allocator,
    resources: []const ResourceDef,
    pack_src_dir: []const u8,
    dst_base: []const u8,
) !void {
    for (resources) |res| {
        switch (res.kind()) {
            .atlas => {
                try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, res.texture, .required);
                if (std.ascii.endsWithIgnoreCase(res.texture, ".png")) {
                    const stem = res.texture[0 .. res.texture.len - 4];
                    for ([_][]const u8{ ".astc", ".rgba" }) |ext| {
                        const sib = try std.mem.concat(allocator, u8, &.{ stem, ext });
                        defer allocator.free(sib);
                        try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, sib, .optional);
                    }
                    // `<stem>.<block>.astc` for every block size (#984): the
                    // ASTC swap may pick any of them.
                    for (std.enums.values(astc_block.Block)) |block| {
                        const sib = try astc_block.perBlockPath(allocator, stem, block);
                        defer allocator.free(sib);
                        try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, sib, .optional);
                    }
                }
            },
            .image => try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, res.image, .required),
            .sound => try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, res.sound, .required),
            .font => try copyOwnFileOutsideAssets(allocator, pack_src_dir, dst_base, res.font, .required),
            .invalid => {},
        }
    }
}

/// Copy one pack-relative file to `<dst_base>/<rel>` unless it lives under
/// `assets/` (the wholesale copy owns those), escapes the pack, or is empty.
/// `.optional`:
/// a missing source is not an error (an absent compressed sibling).
fn copyOwnFileOutsideAssets(
    allocator: std.mem.Allocator,
    pack_src_dir: []const u8,
    dst_base: []const u8,
    rel: []const u8,
    presence: enum { required, optional },
) !void {
    if (rel.len == 0) return;
    if (!staysInsidePack(rel)) return;
    const norm = try std.fs.path.resolvePosix(allocator, &.{rel});
    defer allocator.free(norm);
    if (std.mem.startsWith(u8, norm, "assets/")) return;

    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const src = try std.fs.path.join(allocator, &.{ pack_src_dir, rel });
    defer allocator.free(src);
    const dst = try std.fs.path.join(allocator, &.{ dst_base, rel });
    defer allocator.free(dst);

    const src_parent = std.fs.path.dirname(src) orelse ".";
    var src_dir = cwd.openDir(io, src_parent, .{}) catch |err| switch (err) {
        error.FileNotFound => if (presence == .optional) return else return err,
        else => return err,
    };
    defer src_dir.close(io);
    const name = std.fs.path.basename(src);
    if (presence == .optional) {
        const st = src_dir.statFile(io, name, .{}) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        if (st.kind != .file) return;
    }

    const dst_parent = std.fs.path.dirname(dst) orelse ".";
    try cwd.createDirPath(io, dst_parent);
    var dst_dir = try cwd.openDir(io, dst_parent, .{});
    defer dst_dir.close(io);
    if (write_if_changed.sameFiles(io, src_dir, name, dst_dir, name)) return;
    try src_dir.copyFile(name, dst_dir, name, io, .{});
}

/// Whether `rel` is a relative path that stays below the pack dir, so
/// `<dst_base>/<rel>` cannot land outside `<dst_base>`: no `..` segment,
/// not absolute, and no drive or stream colon. `\` counts as a separator on
/// every host: on Windows the native copy treats it as one, so `..\x.png`
/// must be caught there, and refusing it on POSIX too keeps one rule for
/// every host (#888 review). `processOnePack` refuses such a path at
/// generate time (#974); the asset copy also leaves it uncopied.
fn staysInsidePack(rel: []const u8) bool {
    if (std.fs.path.isAbsolutePosix(rel) or std.fs.path.isAbsoluteWindows(rel)) return false;
    if (std.mem.indexOfScalar(u8, rel, ':') != null) return false;
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return false;
    }
    return true;
}

test "staysInsidePack: refuses .. in either separator, absolute and drive paths (#888)" {
    const inside = [_][]const u8{ "extra/fb.png", "extra\\fb.png", "./ui/cursor.png", "a/./b.png", "x..y.png" };
    for (inside) |p| try testing.expect(staysInsidePack(p));
    const outside = [_][]const u8{
        "../shared.png", "..\\shared.png", "extra/../../x.png",        "extra\\..\\..\\x.png",
        "..",            "/etc/passwd",    "\\\\server\\share\\x.png", "C:\\x.png",
        "C:x.png",       "\\x.png",
    };
    for (outside) |p| testing.expect(!staysInsidePack(p)) catch |err| {
        std.debug.print("accepted as inside the pack: {s}\n", .{p});
        return err;
    };
}

/// An own atlas JSON built in its final form from the pack source (#800).
/// `json` borrows the resource's pack-relative path; `bytes` is owned.
const StagedAtlas = struct {
    json: []const u8,
    bytes: []u8,
};

/// The path of an atlas resource's JSON below the pack's `assets/` dir (what
/// the asset copy walks), or null for a non-atlas resource or a JSON shipped
/// elsewhere (staged all the same, just not skipped by the copy, which never
/// walks them; #863). The path is normalized
/// first (`assets/./tiles.json` -> `tiles.json`) so it matches the copy
/// walk's `/`-joined keys; otherwise the copy would not skip the atlas and
/// would overwrite the staged one on every generate. Caller owns the result.
fn sourceAtlasRel(allocator: std.mem.Allocator, res: ResourceDef) !?[]u8 {
    if (res.kind() != .atlas) return null;
    const norm = try std.fs.path.resolvePosix(allocator, &.{res.json});
    defer allocator.free(norm);
    const prefix = "assets/";
    if (!std.mem.startsWith(u8, norm, prefix)) return null;
    const rel = norm[prefix.len..];
    if (rel.len == 0) return null;
    return try allocator.dupe(u8, rel);
}

test "sourceAtlasRel: normalizes the path below assets/ (#800)" {
    const a = testing.allocator;
    const cases = [_]struct { json: []const u8, want: ?[]const u8 }{
        .{ .json = "assets/tiles.json", .want = "tiles.json" },
        .{ .json = "assets/./tiles.json", .want = "tiles.json" },
        .{ .json = "./assets/sub//tiles.json", .want = "sub/tiles.json" },
        .{ .json = "assets/sub/../tiles.json", .want = "tiles.json" },
        .{ .json = "assets/../tiles.json", .want = null },
        .{ .json = "atlases/tiles.json", .want = null },
    };
    for (cases) |c| {
        const got = try sourceAtlasRel(a, .{ .name = "t", .json = c.json, .texture = "assets/t.png" });
        defer if (got) |g| a.free(g);
        if (c.want) |w| try testing.expectEqualStrings(w, got.?) else try testing.expect(got == null);
    }
}

/// Read cap for a pack atlas JSON at the source.
const source_atlas_max_bytes = 16 * 1024 * 1024;

/// A pack atlas JSON read from the pack SOURCE: its bytes (caller owns them),
/// or why it could not be read.
const SourceAtlasRead = union(enum) {
    bytes: []u8,
    failed: anyerror,
};

/// Read a pack atlas JSON from the pack SOURCE; the target copy is never read
/// instead (#863). A read failure (missing, too large, …) is returned as
/// `.failed` so `processOnePack` can say why in its `error.MissingPackAtlas`
/// message (#874, #885). Only allocation failure is an error.
fn readSourceAtlasDetailed(allocator: std.mem.Allocator, pack_src_dir: []const u8, json: []const u8) !SourceAtlasRead {
    const io = config.globalIo();
    const path = try std.fs.path.join(allocator, &.{ pack_src_dir, json });
    defer allocator.free(path);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(source_atlas_max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = err },
    };
    return .{ .bytes = bytes };
}

/// `readSourceAtlasDetailed`, with any read failure as null: the scan
/// (`collectSourceFrames`) just skips such an atlas.
fn readSourceAtlas(allocator: std.mem.Allocator, pack_src_dir: []const u8, json: []const u8) !?[]u8 {
    return switch (try readSourceAtlasDetailed(allocator, pack_src_dir, json)) {
        .bytes => |b| b,
        .failed => null,
    };
}

/// Why a declared pack file (an atlas texture, #885, or a loose image, sound
/// or font, #886) can't be used from the pack SOURCE, or null when it is
/// there. Only allocation failure is an error.
fn checkSourceFile(allocator: std.mem.Allocator, pack_src_dir: []const u8, rel: []const u8) !?anyerror {
    const io = config.globalIo();
    const path = try std.fs.path.join(allocator, &.{ pack_src_dir, rel });
    defer allocator.free(path);
    // `stat`, not `access`: a declared path that names a directory (or any
    // other non-regular file) must fail the preflight too, not slip through
    // to a copy that has no file to ship.
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        const why: ?anyerror = err;
        return why;
    };
    if (st.kind != .file) {
        const why: ?anyerror = error.NotAFile;
        return why;
    }
    return null;
}

/// The words for a source read failure in a `MissingPackAtlas` /
/// `MissingPackResource` message:
/// "not found", "over the 16 MiB read cap", or "unreadable (<error>)".
fn sourceErrorReason(buf: []u8, err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "not found",
        error.NotAFile => "not a regular file",
        error.StreamTooLong => std.fmt.comptimePrint("over the {d} MiB read cap", .{source_atlas_max_bytes / (1024 * 1024)}),
        else => std.fmt.bufPrint(buf, "unreadable ({s})", .{@errorName(err)}) catch "unreadable",
    };
}

test "sourceErrorReason: tells not found and over the read cap apart (#885)" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("not found", sourceErrorReason(&buf, error.FileNotFound));
    try testing.expectEqualStrings("over the 16 MiB read cap", sourceErrorReason(&buf, error.StreamTooLong));
    try testing.expectEqualStrings("unreadable (AccessDenied)", sourceErrorReason(&buf, error.AccessDenied));
    try testing.expectEqualStrings("not a regular file", sourceErrorReason(&buf, error.NotAFile));
}

/// The pack's OWN bare frame names, read from the SOURCE of each atlas JSON it
/// ships (under `assets/` or not) — the frames `processOnePack` namespaces.
/// `scanPack` uses them to stage the pack's prefabs with their `sprite_name`
/// refs already namespaced, so the prefab is written once in its final form
/// (#800). Caller owns the slice and each string.
pub fn collectSourceFrames(
    allocator: std.mem.Allocator,
    resources: []const ResourceDef,
    pack_src_dir: []const u8,
) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |f| allocator.free(f);
        out.deinit(allocator);
    }
    for (resources) |res| {
        if (res.kind() != .atlas) continue;
        const bytes = (try readSourceAtlas(allocator, pack_src_dir, res.json)) orelse continue;
        defer allocator.free(bytes);
        const frames = try collectAtlasFramesFromBytes(allocator, bytes);
        defer allocator.free(frames);
        var moved: usize = 0;
        errdefer for (frames[moved..]) |f| allocator.free(f);
        for (frames) |f| {
            try out.append(allocator, f);
            moved += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

pub fn freeFrames(allocator: std.mem.Allocator, frames: []const []u8) void {
    for (frames) |f| allocator.free(f);
    allocator.free(frames);
}

/// The frame sets `processPackPrefabs` works with. `own`: every bare frame of
/// the pack's own atlases (rewrite + validation). `dep`: bare
/// `depends_on_resources` frames.
const PrefabFrames = struct {
    own: []const []const u8,
    dep: []const []const u8,
};

/// Rewrite (in place) every pack prefab's `sprite_name` refs that name one of
/// the pack's OWN frames to the namespaced `<pack>/<frame>` form (#574), then
/// validate that every `sprite_name` in the rewritten prefab resolves to a
/// pack frame (`<pack>/…`) or a `depends_on_resources` (bare) frame (#575).
/// A prefab `scanPack` staged (a `.jsonc` with a source under
/// `<pack_src_dir>/prefabs/`) is already namespaced with every frame readable
/// at the source and is only validated: namespacing it again would turn a
/// staged `terrain/a.png` (from `a.png`) into `terrain/terrain/a.png` (#800).
/// A ref to an atlas missing at the source then fails validation loudly
/// instead of picking a frame silently (#863).
fn processPackPrefabs(
    allocator: std.mem.Allocator,
    dst_base: []const u8,
    pack_src_dir: []const u8,
    pack_name: []const u8,
    frames: PrefabFrames,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const prefabs_dir = try std.fs.path.join(allocator, &.{ dst_base, "prefabs" });
    defer allocator.free(prefabs_dir);
    const src_prefabs_dir = try std.fs.path.join(allocator, &.{ pack_src_dir, "prefabs" });
    defer allocator.free(src_prefabs_dir);

    var dir = cwd.openDir(io, prefabs_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    try walkPrefabDir(allocator, dir, prefabs_dir, src_prefabs_dir, pack_name, frames);
}

fn walkPrefabDir(
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    dir_path: []const u8,
    src_dir_path: []const u8,
    pack_name: []const u8,
    frames: PrefabFrames,
) !void {
    const io = config.globalIo();
    var iter = dir.iterate();
    while (try iter.next(io)) |e| {
        switch (e.kind) {
            .directory => {
                const sub_path = try std.fs.path.join(allocator, &.{ dir_path, e.name });
                defer allocator.free(sub_path);
                const src_sub_path = try std.fs.path.join(allocator, &.{ src_dir_path, e.name });
                defer allocator.free(src_sub_path);
                var sub = try dir.openDir(io, e.name, .{ .iterate = true });
                defer sub.close(io);
                try walkPrefabDir(allocator, sub, sub_path, src_sub_path, pack_name, frames);
            },
            .file => {
                if (!std.mem.endsWith(u8, e.name, ".jsonc") and !std.mem.endsWith(u8, e.name, ".json")) continue;
                const path = try std.fs.path.join(allocator, &.{ dir_path, e.name });
                defer allocator.free(path);
                const src_path = try std.fs.path.join(allocator, &.{ src_dir_path, e.name });
                defer allocator.free(src_path);
                // `scanPack` stages exactly the source `.jsonc` prefabs.
                const staged = std.mem.endsWith(u8, e.name, ".jsonc") and
                    if (std.Io.Dir.cwd().access(io, src_path, .{})) |_| true else |_| false;
                try rewriteAndValidatePrefab(allocator, path, !staged, pack_name, frames);
            },
            else => {},
        }
    }
}

/// `rewrite`: false for a prefab `scanPack` staged (already final).
fn rewriteAndValidatePrefab(
    allocator: std.mem.Allocator,
    path: []const u8,
    rewrite: bool,
    pack_name: []const u8,
    frames: PrefabFrames,
) !void {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();

    const src = cwd.readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return error.OutOfMemory,
    };
    defer allocator.free(src);

    const rewritten = if (rewrite)
        try namespaceSpriteRefs(allocator, src, pack_name, frames.own)
    else
        try allocator.dupe(u8, src);
    defer allocator.free(rewritten);

    // Validate BEFORE persisting so a bad ref fails generate rather than
    // leaving a rewritten-but-invalid copy behind.
    try validateSpriteRefs(rewritten, path, pack_name, frames.own, frames.dep);

    if (std.mem.eql(u8, rewritten, src)) return;
    var f = try cwd.createFile(io, path, .{});
    defer f.close(io);
    try f.writeStreamingAll(io, rewritten);
}

// ── pure string/JSON helpers (unit-tested) ──────────────────────────

/// Parse a TexturePacker JSON-hash atlas and return its bare frame names
/// (the keys of the top-level `"frames"` object). Caller owns the slice + each
/// string. A non-atlas / unparseable file yields an empty list.
pub fn collectAtlasFrames(allocator: std.mem.Allocator, json_path: []const u8) ![][]u8 {
    const io = config.globalIo();
    const cwd = std.Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, json_path, allocator, .limited(16 * 1024 * 1024));
    defer allocator.free(bytes);
    return collectAtlasFramesFromBytes(allocator, bytes);
}

pub fn collectAtlasFramesFromBytes(allocator: std.mem.Allocator, bytes: []const u8) ![][]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, bytes, .{}) catch {
        return allocator.alloc([]u8, 0);
    };
    defer parsed.deinit();
    const root = parsed.value;
    if (root != .object) return allocator.alloc([]u8, 0);
    const frames = root.object.get("frames") orelse return allocator.alloc([]u8, 0);
    if (frames != .object) return allocator.alloc([]u8, 0);

    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |s| allocator.free(s);
        out.deinit(allocator);
    }
    var it = frames.object.iterator();
    while (it.next()) |kv| {
        const dup = try allocator.dupe(u8, kv.key_ptr.*);
        errdefer allocator.free(dup);
        try out.append(allocator, dup);
    }
    return out.toOwnedSlice(allocator);
}

/// Prefix each bare frame KEY (`"grass.png":`) with `<pack>/`. A frame name in
/// TexturePacker JSON-hash only ever appears as an object key immediately
/// followed by `:`; the leading `"` and trailing `":` anchor the match so a
/// meta value like `"image": "grass.png"` (png AFTER the colon) is never
/// touched. Caller owns the returned buffer.
pub fn namespaceAtlasFrameKeys(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pack_name: []const u8,
    frames: []const []const u8,
) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator, bytes);

    for (frames) |frame| {
        const needle = try allocator.print("\"{s}\":", .{frame});
        defer allocator.free(needle);
        const replacement = try allocator.print("\"{s}/{s}\":", .{ pack_name, frame });
        defer allocator.free(replacement);
        const next = try replaceAllOwned(allocator, buf.items, needle, replacement);
        defer allocator.free(next);
        buf.deinit(allocator);
        buf = .empty;
        try buf.appendSlice(allocator, next);
    }
    return buf.toOwnedSlice(allocator);
}

/// Rewrite every `sprite_name` value naming one of the pack's OWN frames to
/// `<pack>/<frame>`. Whitespace-tolerant: finds each `"sprite_name"` key, skips
/// to its string value, and prefixes it when the bare value is a pack frame.
/// Returns an owned buffer (identical to input when nothing matched).
pub fn namespaceSpriteRefs(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    pack_name: []const u8,
    frames: []const []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const key = "\"sprite_name\"";
    var i: usize = 0;
    while (i < bytes.len) {
        if (std.mem.startsWith(u8, bytes[i..], key)) {
            // Emit the key, then locate the value string.
            try out.appendSlice(allocator, key);
            var j = i + key.len;
            // skip whitespace + the ':' separator + whitespace
            while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
            if (j < bytes.len and bytes[j] == ':') {
                try out.appendSlice(allocator, bytes[i + key.len .. j + 1]);
                j += 1;
                const ws_start = j;
                while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
                try out.appendSlice(allocator, bytes[ws_start..j]);
                if (j < bytes.len and bytes[j] == '"') {
                    const val_start = j + 1;
                    var k = val_start;
                    while (k < bytes.len and bytes[k] != '"') : (k += 1) {}
                    if (k < bytes.len) {
                        const val = bytes[val_start..k];
                        if (containsStr(frames, val)) {
                            try out.print(allocator, "\"{s}/{s}\"", .{ pack_name, val });
                        } else {
                            try out.appendSlice(allocator, bytes[j .. k + 1]);
                        }
                        i = k + 1;
                        continue;
                    }
                }
                i = j;
                continue;
            }
            i = i + key.len;
            continue;
        }
        try out.append(allocator, bytes[i]);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

/// Validate that every `sprite_name` in `bytes` resolves — either a namespaced
/// `<pack>/…` frame (the pack's own, post-rewrite) or a bare frame provided by
/// a `depends_on_resources` atlas. The first miss is a generate-time error
/// naming the file + line:col of the offending value.
pub fn validateSpriteRefs(
    bytes: []const u8,
    display_path: []const u8,
    pack_name: []const u8,
    own_frames: []const []const u8,
    dep_frames: []const []const u8,
) !void {
    const key = "\"sprite_name\"";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, i, key)) |pos| {
        var j = pos + key.len;
        while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
        if (j >= bytes.len or bytes[j] != ':') {
            i = pos + key.len;
            continue;
        }
        j += 1;
        while (j < bytes.len and (bytes[j] == ' ' or bytes[j] == '\t' or bytes[j] == '\r' or bytes[j] == '\n')) : (j += 1) {}
        if (j >= bytes.len or bytes[j] != '"') {
            i = pos + key.len;
            continue;
        }
        const val_start = j + 1;
        var k = val_start;
        while (k < bytes.len and bytes[k] != '"') : (k += 1) {}
        if (k >= bytes.len) break;
        const val = bytes[val_start..k];
        if (!spriteRefResolves(val, pack_name, own_frames, dep_frames)) {
            const loc = scene_name_lint.locOf(bytes, val_start);
            std.debug.print(
                "labelle-assembler: pack '{s}' prefab '{s}':{d}:{d} references sprite '{s}' " ++
                    "that no shipped or declared atlas provides.\n" ++
                    "  A pack sprite must resolve to a frame in one of the pack's own atlases " ++
                    "(its `.resources`) or an atlas named in `depends_on_resources`.\n",
                .{ pack_name, display_path, loc.line, loc.col, val },
            );
            return error.DanglingSpriteRef;
        }
        i = k + 1;
    }
}

fn spriteRefResolves(
    val: []const u8,
    pack_name: []const u8,
    own_frames: []const []const u8,
    dep_frames: []const []const u8,
) bool {
    // Own frame post-rewrite: "<pack>/<frame>".
    if (std.mem.startsWith(u8, val, pack_name) and
        val.len > pack_name.len and val[pack_name.len] == '/')
    {
        const bare = val[pack_name.len + 1 ..];
        if (containsStr(own_frames, bare)) return true;
    }
    // A bare ref covered by a depends_on atlas.
    if (containsStr(dep_frames, val)) return true;
    // Already-namespaced game/other-unit ref (path-like) is left to that
    // unit's own validation — accept a value that itself contains a '/'
    // (idiomatic path-like frame the pack didn't ship, e.g. `cloud_day/x.png`).
    if (std.mem.indexOfScalar(u8, val, '/') != null and
        !std.mem.startsWith(u8, val, pack_name))
    {
        return true;
    }
    return false;
}

// ── #575: scene auto-wiring ──────────────────────────────────────────

/// Add each pack's non-lazy resources to any scene manifest that instantiates
/// one of that pack's prefabs (labelle-assembler#575), so a scene using
/// `sky__sky_system` preloads the sky pack's atlases without hand-editing
/// `meta.assets`. A pack resource declared `lazy = true` is skipped — it rides
/// the streaming catalog and loads on first use.
///
/// Mutates `manifests` in place: an augmented manifest's `assets` slice (and
/// its added strings) are re-allocated from `allocator`, so the existing
/// `freeManifests` frees them uniformly. No-op when no scene references a
/// pack prefab (byte-identical output).
pub fn autoWireScenes(
    allocator: std.mem.Allocator,
    manifests: []scene_manifest.SceneManifest,
    pack_entries: []const PackEntry,
    scenes_dir: []const u8,
) !void {
    if (pack_entries.len == 0) return;

    for (manifests) |*m| {
        const scene_path = try allocator.print("{s}/{s}.jsonc", .{ scenes_dir, m.name });
        defer allocator.free(scene_path);
        const refs = scene_manifest.scanScenePrefabRefs(allocator, scene_path) catch continue;
        defer scene_manifest.freePrefabRefs(allocator, refs);
        if (refs.len == 0) continue;

        // Collect the non-lazy resource names of every pack this scene uses.
        var add: std.ArrayList([]const u8) = .empty;
        // The buffer is always freed; the in-progress dup'd strings are freed
        // ONLY on the error path (on success they are moved into `new_assets`
        // and `add` is cleared, so this errdefer then frees nothing — no
        // double-free of the transferred strings).
        defer add.deinit(allocator);
        errdefer for (add.items) |s| allocator.free(s);
        for (pack_entries) |e| {
            if (e.manifest.resources.len == 0) continue;
            if (!sceneUsesPack(refs, e.plugin.name)) continue;
            for (e.manifest.resources) |res| {
                if (res.lazy orelse false) continue; // lazy rides streaming
                const ns = try allocator.print("{s}__{s}", .{ e.plugin.name, res.name });
                defer allocator.free(ns);
                if (!containsStr(m.assets, ns) and !containsStrList(add.items, ns)) {
                    const dup = try allocator.dupe(u8, ns);
                    errdefer allocator.free(dup);
                    try add.append(allocator, dup);
                }
            }
        }
        if (add.items.len == 0) continue;

        // Re-materialise `assets` = old ++ additions (old freed). The alloc is
        // the last fallible op; if it throws the errdefer above frees the added
        // strings. After the move, clear `add` so its errdefer owns nothing.
        const new_assets = try allocator.alloc([]const u8, m.assets.len + add.items.len);
        for (m.assets, 0..) |s, idx| new_assets[idx] = s; // move ownership
        for (add.items, 0..) |s, idx| new_assets[m.assets.len + idx] = s;
        add.clearRetainingCapacity();
        if (m.assets.len > 0) allocator.free(m.assets);
        m.assets = new_assets;
    }
}

fn sceneUsesPack(refs: []const []const u8, pack_name: []const u8) bool {
    for (refs) |ref| {
        // A pack prefab is referenced as `<pack>__<name>`.
        if (std.mem.startsWith(u8, ref, pack_name) and
            ref.len > pack_name.len + 1 and
            ref[pack_name.len] == '_' and ref[pack_name.len + 1] == '_')
        {
            return true;
        }
    }
    return false;
}

// ── small shared utilities ──────────────────────────────────────────

fn findResource(resources: []const ResourceDef, name: []const u8) ?ResourceDef {
    for (resources) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

fn containsStr(list: []const []const u8, needle: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s, needle)) return true;
    return false;
}

fn containsStrList(list: []const []const u8, needle: []const u8) bool {
    return containsStr(list, needle);
}

fn replaceAllOwned(allocator: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const count = std.mem.count(u8, input, needle);
    if (count == 0) return allocator.dupe(u8, input);
    const out_len = input.len - count * needle.len + count * replacement.len;
    const out = try allocator.alloc(u8, out_len);
    _ = std.mem.replace(u8, input, needle, replacement, out);
    return out;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "namespaceAtlasFrameKeys: prefixes bare frame keys, leaves meta value alone" {
    const src =
        \\{ "frames": { "grass.png": { "frame": { "x": 0 } }, "dirt.png": {} },
        \\  "meta": { "image": "grass.png" } }
    ;
    const frames = [_][]const u8{ "grass.png", "dirt.png" };
    const got = try namespaceAtlasFrameKeys(testing.allocator, src, "terrain", &frames);
    defer testing.allocator.free(got);

    try testing.expect(std.mem.indexOf(u8, got, "\"terrain/grass.png\":") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"terrain/dirt.png\":") != null);
    // The meta value (png after a colon) is NOT rewritten.
    try testing.expect(std.mem.indexOf(u8, got, "\"image\": \"grass.png\"") != null);
    // No bare frame key survives.
    try testing.expect(std.mem.indexOf(u8, got, "\"grass.png\":") == null);
}

test "namespaceSpriteRefs: prefixes only known frames, tolerates whitespace" {
    const src =
        \\{ "Sprite": { "sprite_name": "grass.png" },
        \\  "Other":  { "sprite_name":"unknown.png" },
        \\  "Third":  { "sprite_name" :  "dirt.png" } }
    ;
    const frames = [_][]const u8{ "grass.png", "dirt.png" };
    const got = try namespaceSpriteRefs(testing.allocator, src, "terrain", &frames);
    defer testing.allocator.free(got);

    try testing.expect(std.mem.indexOf(u8, got, "\"sprite_name\": \"terrain/grass.png\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\"sprite_name\" :  \"terrain/dirt.png\"") != null);
    // Unknown frame (not shipped by the pack) is left bare for validation to catch.
    try testing.expect(std.mem.indexOf(u8, got, "\"unknown.png\"") != null);
}

test "namespaceSpriteRefs: no known frames → byte-identical" {
    const src = "{ \"Sprite\": { \"sprite_name\": \"grass.png\" } }";
    const frames = [_][]const u8{};
    const got = try namespaceSpriteRefs(testing.allocator, src, "terrain", &frames);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(src, got);
}

test "collectAtlasFramesFromBytes: reads frame keys" {
    const src = "{ \"frames\": { \"a.png\": {}, \"b.png\": {} }, \"meta\": {} }";
    const frames = try collectAtlasFramesFromBytes(testing.allocator, src);
    defer {
        for (frames) |f| testing.allocator.free(f);
        testing.allocator.free(frames);
    }
    try testing.expectEqual(@as(usize, 2), frames.len);
}

test "validateSpriteRefs: dangling own-namespaced ref errors" {
    // Post-rewrite the pack references `terrain/missing.png` but only ships grass.
    const src = "{ \"Sprite\": { \"sprite_name\": \"terrain/missing.png\" } }";
    const own = [_][]const u8{"grass.png"};
    const dep = [_][]const u8{};
    const r = validateSpriteRefs(src, "prefabs/x.jsonc", "terrain", &own, &dep);
    try testing.expectError(error.DanglingSpriteRef, r);
}

test "validateSpriteRefs: own + depends_on frames both resolve" {
    const src =
        \\{ "A": { "sprite_name": "terrain/grass.png" },
        \\  "B": { "sprite_name": "hero_idle.png" } }
    ;
    const own = [_][]const u8{"grass.png"};
    const dep = [_][]const u8{"hero_idle.png"};
    try validateSpriteRefs(src, "prefabs/x.jsonc", "terrain", &own, &dep);
}

test "mergePackResources: no pack resources → byte-identical game list" {
    const game = [_]ResourceDef{
        .{ .name = "background", .json = "assets/bg.json", .texture = "assets/bg.png" },
    };
    var merged = try mergePackResources(testing.allocator, &game, &.{});
    defer merged.deinit();
    try testing.expectEqual(@as(usize, 1), merged.resources.len);
    try testing.expectEqualStrings("background", merged.resources[0].name);
    try testing.expectEqualStrings("assets/bg.json", merged.resources[0].json);
}

test "spriteRefResolves: path-like foreign ref is accepted" {
    const own = [_][]const u8{"grass.png"};
    const dep = [_][]const u8{};
    // A path-like value the pack didn't ship (e.g. another unit's frame) is
    // left for that unit's own validation, not flagged here.
    try testing.expect(spriteRefResolves("cloud_day/cloud_7.png", "terrain", &own, &dep));
    try testing.expect(!spriteRefResolves("bare_unknown.png", "terrain", &own, &dep));
}

test "mergePackResources: pack atlas merges namespaced + repathed" {
    const game = [_]ResourceDef{
        .{ .name = "background", .json = "assets/bg.json", .texture = "assets/bg.png" },
    };
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.png", .lazy = true },
        },
        .allocator = testing.allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "terrain" }, .manifest = manifest }};

    var merged = try mergePackResources(testing.allocator, &game, &entries);
    defer merged.deinit();

    try testing.expectEqual(@as(usize, 3), merged.resources.len);
    // Game resource stays byte-identical and comes first.
    try testing.expectEqualStrings("background", merged.resources[0].name);
    // Pack atlases are namespaced <pack>__<name> + repathed into packs/<pack>/…
    try testing.expectEqualStrings("terrain__tiles", merged.resources[1].name);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.json", merged.resources[1].json);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.png", merged.resources[1].texture);
    try testing.expectEqualStrings("terrain__props", merged.resources[2].name);
    try testing.expectEqual(true, merged.resources[2].lazy.?);
}

test "mergePackResources: a pack's loose `.image` repaths like any other asset (#675)" {
    const game = [_]ResourceDef{
        .{ .name = "portrait", .image = "assets/portrait.png" },
    };
    const manifest = plugin_manifest.PackManifest{
        .name = "ui",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "cursor", .image = "assets/cursor.png" },
        },
        .allocator = testing.allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "ui" }, .manifest = manifest }};

    var merged = try mergePackResources(testing.allocator, &game, &entries);
    defer merged.deinit();

    try testing.expectEqual(@as(usize, 2), merged.resources.len);
    // Game resource verbatim, pack resource namespaced + repathed.
    try testing.expectEqualStrings("assets/portrait.png", merged.resources[0].image);
    try testing.expectEqualStrings("ui__cursor", merged.resources[1].name);
    try testing.expectEqualStrings("packs/ui/assets/cursor.png", merged.resources[1].image);
    try testing.expectEqual(config.ResourceKind.image, merged.resources[1].kind());
}

test "mergePackResources: a pack's `.grid` survives the merge so codegen can refuse it (#675)" {
    // Grid expansion runs over the GAME's resources, before this merge and
    // against `game_dir` — a pack ships its image somewhere else entirely, so
    // there is no expansion pass for it. Carrying the field through (rather
    // than dropping it) is what lets `validateResources` name the resource in
    // its refusal; dropped, the entry would emit as a frameless loose image.
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .image = "assets/tiles.png", .grid = .{ .tile_width = 16, .tile_height = 16 } },
        },
        .allocator = testing.allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "terrain" }, .manifest = manifest }};

    var merged = try mergePackResources(testing.allocator, &.{}, &entries);
    defer merged.deinit();

    try testing.expectEqual(@as(usize, 1), merged.resources.len);
    try testing.expectEqualStrings("terrain__tiles", merged.resources[0].name);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.png", merged.resources[0].image);
    try testing.expect(merged.resources[0].grid != null);
    try testing.expectEqual(@as(u32, 16), merged.resources[0].grid.?.tile_width);
}

test "preferCompressedPackTextures: probes the pack SOURCE dir, astc wins, png fallback" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Pack source lives OUTSIDE any `packs/` layout (the `local:`/`@libs/`
    // shape the game_dir-relative probe got wrong — labelle-cli#315 review):
    // one atlas with an .astc sibling, one without any sibling.
    try tmp.dir.createDirPath(tio, "elsewhere/terrain/assets");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.astc", "ASTCDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/props.png", "PNGDATA");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "elsewhere/terrain", allocator);
    defer allocator.free(src_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.png" },
        },
        .allocator = allocator,
    };
    var entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    entry.src_dir = src_path;

    const game = [_]ResourceDef{.{ .name = "g", .json = "assets/g.json", .texture = "assets/g.png" }};
    var merged = try mergePackResources(allocator, &game, &.{entry});
    defer merged.deinit();

    try preferCompressedPackTextures(allocator, tio, &merged, game.len, &.{entry}, "/nonexistent-game-dir", .{}, false);

    // Game entry untouched; sibling-backed pack atlas swapped; no-sibling
    // atlas keeps its .png (the additive fallback).
    try testing.expectEqualStrings("assets/g.png", merged.resources[0].texture);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.astc", merged.resources[1].texture);
    try testing.expectEqualStrings("packs/terrain/assets/props.png", merged.resources[2].texture);

    // With compression off, .astc is NOT preferred (rgba-only probe).
    var merged2 = try mergePackResources(allocator, &game, &.{entry});
    defer merged2.deinit();
    try preferCompressedPackTextures(allocator, tio, &merged2, game.len, &.{entry}, "/nonexistent-game-dir", null, false);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.png", merged2.resources[1].texture);
}

test "preferCompressedPackTextures: per-block sibling first, by the pack atlas's own name (#984)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.astc", "ASTC");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.8x8.astc", "ASTC8");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.4x4.astc", "ASTC4");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/props.png", "PNGDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/props.astc", "ASTC");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "elsewhere/terrain", allocator);
    defer allocator.free(src_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.png" },
        },
        .allocator = allocator,
    };
    var entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    entry.src_dir = src_path;
    const picker: astc_block.Picker = .{ .caps = .{ .blocks = .initMany(&.{ .@"4x4", .@"8x8" }), .default_block = .@"8x8" } };

    var merged = try mergePackResources(allocator, &.{}, &.{entry});
    defer merged.deinit();
    try preferCompressedPackTextures(allocator, tio, &merged, 0, &.{entry}, "/nonexistent-game-dir", picker, false);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.8x8.astc", merged.resources[0].texture);
    // No per-block file: the legacy sibling.
    try testing.expectEqualStrings("packs/terrain/assets/props.astc", merged.resources[1].texture);

    // An override names the atlas as the pack manifest does.
    const overrides = [_]astc_block.Override{.{ .atlas = "tiles", .block = .@"4x4" }};
    var with = picker;
    with.overrides = &overrides;
    var merged2 = try mergePackResources(allocator, &.{}, &.{entry});
    defer merged2.deinit();
    try preferCompressedPackTextures(allocator, tio, &merged2, 0, &.{entry}, "/nonexistent-game-dir", with, false);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.4x4.astc", merged2.resources[0].texture);
}

test "preferCompressedPackTextures and the outside-assets copy: an uppercase `.PNG` gets the same siblings (#984)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const atlas_json =
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "x.PNG" } }
    ;
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json", atlas_json);
    try writeTestFile(tmp.dir, "src/terrain/assets/props.json", atlas_json);
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.PNG", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.8x8.astc", "ASTC8");
    try writeTestFile(tmp.dir, "src/terrain/assets/props.PNG", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/assets/props.rgba", "RGBA");
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.PNG" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.PNG", "PNG");
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.8x8.astc", "ASTC8");
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const resources = [_]ResourceDef{
        .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.PNG" },
        .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.PNG" },
        .{ .name = "fb", .json = "extra/fb.json", .texture = "extra/fb.PNG" },
    };
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &resources,
        .allocator = allocator,
    };
    var entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    entry.src_dir = src_path;
    const picker: astc_block.Picker = .{ .caps = .{ .blocks = .initMany(&.{ .@"4x4", .@"8x8" }), .default_block = .@"8x8" } };

    var merged = try mergePackResources(allocator, &.{}, &.{entry});
    defer merged.deinit();
    try processOnePack(allocator, entry, merged.resources, src_path, target_path);
    try preferCompressedPackTextures(allocator, tio, &merged, 0, &.{entry}, "/nonexistent-game-dir", picker, false);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.8x8.astc", merged.resources[0].texture);
    try testing.expectEqualStrings("packs/terrain/assets/props.rgba", merged.resources[1].texture);
    try testing.expectEqualStrings("packs/terrain/extra/fb.8x8.astc", merged.resources[2].texture);
    // The sibling of the `.PNG` outside assets/ rode along with it.
    _ = try tmp.dir.statFile(tio, "target/packs/terrain/extra/fb.8x8.astc", .{});
}

test "preferCompressedPackTextures: wasm keeps the pack PNG as texture_fallback (labelle-bgfx#134)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(tio, "elsewhere/terrain/assets");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/tiles.astc", "ASTCDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/props.png", "PNGDATA");
    try writeTestFile(tmp.dir, "elsewhere/terrain/assets/props.rgba", "RGBADATA");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "elsewhere/terrain", allocator);
    defer allocator.free(src_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.png" },
        },
        .allocator = allocator,
    };
    var entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    entry.src_dir = src_path;

    // Web target: the ASTC swap records the repathed PNG; an `.rgba` swap
    // does NOT (every backend decodes it, no browser caps involved).
    var web = try mergePackResources(allocator, &.{}, &.{entry});
    defer web.deinit();
    try preferCompressedPackTextures(allocator, tio, &web, 0, &.{entry}, "/nonexistent-game-dir", .{}, true);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.astc", web.resources[0].texture);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.png", web.resources[0].texture_fallback.?);
    try testing.expectEqualStrings("packs/terrain/assets/props.rgba", web.resources[1].texture);
    try testing.expect(web.resources[1].texture_fallback == null);

    // The emitted pack line picks between both repathed files.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try resource_loader.emitResourceLoad(&aw.writer, web.resources[0], .try_style);
    try testing.expect(std.mem.indexOf(u8, aw.written(), "pickCompressedTexture(@embedFile(\"packs/terrain/assets/tiles.astc\"), @embedFile(\"packs/terrain/assets/tiles.png\"))") != null);

    // Any other target (android here): swapped, but no fallback kept.
    var apk = try mergePackResources(allocator, &.{}, &.{entry});
    defer apk.deinit();
    try preferCompressedPackTextures(allocator, tio, &apk, 0, &.{entry}, "/nonexistent-game-dir", .{}, false);
    try testing.expectEqualStrings("packs/terrain/assets/tiles.astc", apk.resources[0].texture);
    try testing.expect(apk.resources[0].texture_fallback == null);
}

test "mergePackResources: a pack-authored texture_fallback is never carried (labelle-bgfx#134)" {
    // The merge builds each entry field by field, so the derived field can't
    // be smuggled in through a pack manifest either.
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{.{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png", .texture_fallback = "assets/evil.png" }},
        .allocator = testing.allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "terrain" }, .manifest = manifest }};
    var merged = try mergePackResources(testing.allocator, &.{}, &entries);
    defer merged.deinit();
    try testing.expect(merged.resources[0].texture_fallback == null);
}

test "processOnePack: copies assets, namespaces atlas + prefab, validates" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Pack source: assets/tiles.json (frames grass.png, dirt.png).
    try tmp.dir.createDirPath(tio, "src/terrain/assets");
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} }, "dirt.png": {} }, "meta": { "image": "tiles.png" } }
    );
    // A (dummy) texture so the copy has something to move.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    // The pack prefab is copied to the TARGET by scanPack in the real flow; the
    // rewrite pass reads it from there, so stage it under target/packs/terrain.
    try tmp.dir.createDirPath(tio, "target/packs/terrain/prefabs");
    try writeTestFile(tmp.dir, "target/packs/terrain/prefabs/tile.jsonc",
        \\{ "Sprite": { "sprite_name": "grass.png" } }
    );

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    try processOnePack(allocator, entry, &.{}, src_path, target_path);

    // Atlas copied + frame keys namespaced.
    const atlas = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/assets/tiles.json", allocator, .limited(1 << 20));
    defer allocator.free(atlas);
    try testing.expect(std.mem.indexOf(u8, atlas, "\"terrain/grass.png\":") != null);
    try testing.expect(std.mem.indexOf(u8, atlas, "\"grass.png\":") == null);

    // Prefab sprite_name rewritten to the namespaced frame.
    const prefab = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/tile.jsonc", allocator, .limited(1 << 20));
    defer allocator.free(prefab);
    try testing.expect(std.mem.indexOf(u8, prefab, "\"terrain/grass.png\"") != null);
}

test "processOnePack: a dangling sprite ref fails generate" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(tio, "src/terrain/assets");
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": {} }, "meta": {} }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try tmp.dir.createDirPath(tio, "target/packs/terrain/prefabs");
    // References a frame the pack does NOT ship — the silent-blank case.
    try writeTestFile(tmp.dir, "target/packs/terrain/prefabs/bad.jsonc",
        \\{ "Sprite": { "sprite_name": "missing.png" } }
    );

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{.{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" }},
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    const r = processOnePack(allocator, entry, &.{}, src_path, target_path);
    try testing.expectError(error.DanglingSpriteRef, r);
}

test "processOnePack: an unmet depends_on_resources is a generate error (#300)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A pack/plugin overlay that declares it draws from a game atlas which is
    // NOT in the merged resource set → the hidden-contract miss must fail
    // generate rather than blank at runtime (labelle-cli#300 validation, run
    // assembler-side).
    try tmp.dir.createDirPath(tio, "src/overlay");
    try tmp.dir.createDirPath(tio, "target/packs/overlay");
    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/overlay", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "overlay",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .depends_on_resources = &.{"characters"},
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "overlay" }, .manifest = manifest };

    // Merged set does NOT contain "characters".
    const merged = [_]ResourceDef{
        .{ .name = "background", .json = "bg.json", .texture = "bg.png" },
    };
    const r = processOnePack(allocator, entry, &merged, src_path, target_path);
    try testing.expectError(error.UnknownResourceDependency, r);
}

test "processOnePack: a met depends_on_resources validates the overlay (#300)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The game atlas the overlay depends on exists in the merged set and its
    // JSON ships at the target — the overlay's prefab references a frame that
    // atlas provides, so validation passes.
    try tmp.dir.createDirPath(tio, "src/overlay");
    try writeTestFile(tmp.dir, "target/characters.json",
        \\{ "frames": { "hero_idle.png": { "frame": {} } }, "meta": {} }
    );
    try tmp.dir.createDirPath(tio, "target/packs/overlay/prefabs");
    try writeTestFile(tmp.dir, "target/packs/overlay/prefabs/hero.jsonc",
        \\{ "Sprite": { "sprite_name": "hero_idle.png" } }
    );

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/overlay", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "overlay",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .depends_on_resources = &.{"characters"},
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "overlay" }, .manifest = manifest };

    const merged = [_]ResourceDef{
        .{ .name = "characters", .json = "characters.json", .texture = "characters.png" },
    };
    // No error — the overlay's `hero_idle.png` resolves via the depends_on atlas.
    try processOnePack(allocator, entry, &merged, src_path, target_path);
}

test "pack .resources: a second generate leaves the staged atlas + prefab untouched (#800)" {
    try expectSecondGenerateUntouched("assets/tiles.json");
}

test "pack .resources: a non-canonical atlas path (assets/./tiles.json) is skipped by the copy too (#800)" {
    try expectSecondGenerateUntouched("assets/./tiles.json");
}

fn expectSecondGenerateUntouched(atlas_json: []const u8) !void {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/prefabs/tile.jsonc",
        \\{ "Sprite": { "sprite_name": "grass.png" } }
    );
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{.{ .name = "tiles", .json = atlas_json, .texture = "assets/tiles.png" }},
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    // The generate order: pack scan (stages the prefabs), then the asset pass.
    const Run = struct {
        fn go(e: PackEntry, src: []const u8, target: []const u8) !void {
            const a = testing.allocator;
            const frames = try collectSourceFrames(a, e.manifest.resources, src);
            defer freeFrames(a, frames);
            var scanned = try pack_scan.scanPackWithFrames(a, src, target, e.plugin.name, frames);
            scanned.deinit(a);
            try processOnePack(a, e, &.{}, src, target);
        }
    };
    try Run.go(entry, src_path, target_path);

    const staged = [_][]const u8{
        "target/packs/terrain/assets/tiles.json",
        "target/packs/terrain/assets/tiles.png",
        "target/packs/terrain/prefabs/tile.jsonc",
    };
    const atlas = try tmp.dir.readFileAlloc(tio, staged[0], allocator, .limited(1 << 20));
    defer allocator.free(atlas);
    try testing.expect(std.mem.indexOf(u8, atlas, "\"terrain/grass.png\":") != null);
    const prefab = try tmp.dir.readFileAlloc(tio, staged[2], allocator, .limited(1 << 20));
    defer allocator.free(prefab);
    try testing.expect(std.mem.indexOf(u8, prefab, "\"terrain/grass.png\"") != null);

    // Pin every staged mtime to a known past value: a rewrite on the second
    // run moves it to "now", even within the filesystem's mtime granularity.
    // Zig 0.17.1's `Dir.setTimestamps` panics on Windows ("TODO implement
    // dirSetTimestamps windows"), so the mtime half is POSIX-only.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const pinned: std.Io.Timestamp = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s };
    for (staged) |rel| try tmp.dir.setTimestamps(tio, rel, .{ .modify_timestamp = .{ .new = pinned } });

    try Run.go(entry, src_path, target_path);

    for (staged) |rel| {
        const st = try tmp.dir.statFile(tio, rel, .{});
        testing.expectEqual(pinned.nanoseconds, st.mtime.nanoseconds) catch |err| {
            std.debug.print("rewritten on an unchanged generate: {s}\n", .{rel});
            return err;
        };
    }
}

test "pack .resources: a staged sprite ref is namespaced once, not again by the asset pass (#800)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // The pack ships BOTH `a.png` and `terrain/a.png`: namespacing a staged
    // `terrain/a.png` a second time would silently pick the other frame.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "terrain/a.png": { "frame": {} }, "a.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/prefabs/bare.jsonc",
        \\{ "Sprite": { "sprite_name": "a.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/prefabs/nested.jsonc",
        \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
    );
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{.{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" }},
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    // Twice: the second generate must not move the refs either.
    for (0..2) |_| {
        const frames = try collectSourceFrames(allocator, entry.manifest.resources, src_path);
        defer freeFrames(allocator, frames);
        var scanned = try pack_scan.scanPackWithFrames(allocator, src_path, target_path, "terrain", frames);
        scanned.deinit(allocator);
        try processOnePack(allocator, entry, &.{}, src_path, target_path);

        const bare = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/bare.jsonc", allocator, .limited(1 << 20));
        defer allocator.free(bare);
        try testing.expectEqualStrings(
            \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
        , bare);
        const nested = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/nested.jsonc", allocator, .limited(1 << 20));
        defer allocator.free(nested);
        try testing.expectEqualStrings(
            \\{ "Sprite": { "sprite_name": "terrain/terrain/a.png" } }
        , nested);
    }
}

test "pack .resources: an atlas outside assets/ is applied by the scan, once — even when pass 1 reorders the refs (#800)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `a.png` is in the `assets/` atlas, `terrain/a.png` in an atlas outside
    // `assets/`. The flat prefab declares a pack component, so the scan's
    // pass 1 moves `Sprite` into `components` AHEAD of `children`: the refs
    // swap order. Each must be namespaced exactly once.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.json",
        \\{ "frames": { "terrain/a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.png", "PNGDATA");
    // A leftover target copy of the outside-`assets/` atlas: never read back
    // or namespaced in place, it is overwritten from the source (#863).
    try writeTestFile(tmp.dir, "target/packs/terrain/extra/fb.json",
        \\{ "frames": { "terrain/a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/components/worker.zig", "pub const Worker = struct {};\n");
    try writeTestFile(tmp.dir, "src/terrain/prefabs/bare.jsonc",
        \\{ "Sprite": { "sprite_name": "a.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/prefabs/nested.jsonc",
        \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/prefabs/flat.jsonc",
        \\{ "Worker": {}, "children": [{ "Sprite": { "sprite_name": "terrain/a.png" } }], "Sprite": { "sprite_name": "a.png" } }
    );

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "fb", .json = "extra/fb.json", .texture = "extra/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    // Twice: the second generate must neither compound the outside-`assets/`
    // atlas's keys (`terrain/terrain/terrain/a.png`) nor move the refs (#863).
    for (0..2) |_| {
        const frames = try collectSourceFrames(allocator, entry.manifest.resources, src_path);
        defer freeFrames(allocator, frames);
        var scanned = try pack_scan.scanPackWithFrames(allocator, src_path, target_path, "terrain", frames);
        scanned.deinit(allocator);
        try processOnePack(allocator, entry, &.{}, src_path, target_path);

        const fb = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/extra/fb.json", allocator, .limited(1 << 20));
        defer allocator.free(fb);
        try testing.expectEqualStrings(
            \\{ "frames": { "terrain/terrain/a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
        , fb);
        // Its texture is outside `assets/` too, and the merged resource points
        // at `packs/terrain/extra/fb.png`: it must be in the target (#888).
        const fb_png = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/extra/fb.png", allocator, .limited(1 << 20));
        defer allocator.free(fb_png);
        try testing.expectEqualStrings("PNGDATA", fb_png);
        const bare = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/bare.jsonc", allocator, .limited(1 << 20));
        defer allocator.free(bare);
        try testing.expectEqualStrings(
            \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
        , bare);
        const nested = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/nested.jsonc", allocator, .limited(1 << 20));
        defer allocator.free(nested);
        try testing.expectEqualStrings(
            \\{ "Sprite": { "sprite_name": "terrain/terrain/a.png" } }
        , nested);
        const flat = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/prefabs/flat.jsonc", allocator, .limited(1 << 20));
        defer allocator.free(flat);
        testing.expect(std.mem.indexOf(u8, flat, "[{ \"Sprite\": { \"sprite_name\": \"terrain/terrain/a.png\" } }]") != null and
            std.mem.indexOf(u8, flat, "\"Sprite\": { \"sprite_name\": \"terrain/a.png\" }") != null) catch |err| {
            std.debug.print("flat prefab staged as:\n{s}\n", .{flat});
            return err;
        };
    }
}

test "pack .resources: an assets/ atlas unreadable at the source fails generate and is not copied raw over its target copy (#863, #874)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `assets/big.json` exists at the source but is over the 16 MiB read cap.
    // That is a generate error (#874), raised before the asset copy: streaming
    // it raw would put bare, un-namespaced keys over the target.
    {
        try tmp.dir.createDirPath(tio, "src/terrain/assets");
        var f = try tmp.dir.createFile(tio, "src/terrain/assets/big.json", .{});
        defer f.close(tio);
        try f.writeStreamingAll(tio, "{ \"frames\": { \"a.png\": { \"frame\": {} } } }");
        const pad = try allocator.alloc(u8, 1 << 20);
        defer allocator.free(pad);
        @memset(pad, ' ');
        for (0..17) |_| try f.writeStreamingAll(tio, pad);
    }
    try writeTestFile(tmp.dir, "src/terrain/assets/big.png", "PNGDATA");
    const stale =
        \\{ "frames": { "terrain/a.png": { "frame": {} } } }
    ;
    try writeTestFile(tmp.dir, "target/packs/terrain/assets/big.json", stale);

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "big", .json = "assets/big.json", .texture = "assets/big.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));
    // The message says why: over the read cap, not missing (#885).
    const read = try readSourceAtlasDetailed(allocator, src_path, "assets/big.json");
    try testing.expectEqual(error.StreamTooLong, read.failed);

    const big = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/assets/big.json", allocator, .limited(32 << 20));
    defer allocator.free(big);
    try testing.expectEqualStrings(stale, big);
}

test "pack .resources: an atlas missing at the source fails generate, and its stale target copy is left alone (#863, #874)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `fb` is declared but gone from the source; an older generate left a
    // target copy holding a bare `a.png`. A `terrain/a.png` ref must not
    // resolve through that stale copy: the missing atlas fails generate.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    const stale =
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    ;
    try writeTestFile(tmp.dir, "target/packs/terrain/extra/fb.json", stale);
    try writeTestFile(tmp.dir, "src/terrain/prefabs/tile.jsonc",
        \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
    );

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "fb", .json = "extra/fb.json", .texture = "extra/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    const frames = try collectSourceFrames(allocator, entry.manifest.resources, src_path);
    defer freeFrames(allocator, frames);
    var scanned = try pack_scan.scanPackWithFrames(allocator, src_path, target_path, "terrain", frames);
    scanned.deinit(allocator);
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));

    const fb = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/extra/fb.json", allocator, .limited(1 << 20));
    defer allocator.free(fb);
    try testing.expectEqualStrings(stale, fb);
}

test "pack .resources: a <pack>/x ref to a missing atlas does not resolve to a bare x in another own atlas (#874)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `tiles` ships a bare `a.png` (namespaced to `terrain/a.png`); `fb`, whose
    // frame the prefab means by `terrain/a.png`, is missing at the source. The
    // ref must not silently pick `tiles`' frame.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/prefabs/tile.jsonc",
        \\{ "Sprite": { "sprite_name": "terrain/a.png" } }
    );

    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "fb", .json = "assets/fb.json", .texture = "assets/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    const frames = try collectSourceFrames(allocator, entry.manifest.resources, src_path);
    defer freeFrames(allocator, frames);
    var scanned = try pack_scan.scanPackWithFrames(allocator, src_path, target_path, "terrain", frames);
    scanned.deinit(allocator);
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));
}

test "pack .resources: a missing atlas no prefab refers to fails generate instead of shipping its stale target copy (#882)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // No prefab at all: before #874 nothing failed, and the merged resource
    // list kept serving the stale `packs/terrain/assets/fb.json`.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    const stale =
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    ;
    try writeTestFile(tmp.dir, "target/packs/terrain/assets/fb.json", stale);

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "fb", .json = "assets/fb.json", .texture = "assets/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));

    // Raised before the asset copy: nothing in the target was touched.
    const fb = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/assets/fb.json", allocator, .limited(1 << 20));
    defer allocator.free(fb);
    try testing.expectEqualStrings(stale, fb);
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/terrain/assets/tiles.json", .{}));
}

test "pack .resources: an atlas texture missing at the source fails generate instead of shipping its stale target copy (#885)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // `fb.json` is still at the source but `fb.png` is gone; an older generate
    // left a target copy of the PNG. The asset copy never prunes the target,
    // so without the check the merged resource list would serve that stale PNG.
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/assets/tiles.png", "PNGDATA");
    try writeTestFile(tmp.dir, "src/terrain/assets/fb.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    );
    try writeTestFile(tmp.dir, "target/packs/terrain/assets/fb.png", "STALEPNG");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "fb", .json = "assets/fb.json", .texture = "assets/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));

    // Raised before the asset copy: nothing in the target was touched.
    const fb = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/assets/fb.png", allocator, .limited(1 << 20));
    defer allocator.free(fb);
    try testing.expectEqualStrings("STALEPNG", fb);
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/terrain/assets/fb.json", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/terrain/assets/tiles.png", .{}));
}

test "pack .resources: an atlas texture outside assets/ missing at the source fails generate (#885)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // No earlier copy at all: without the check this would only fail at
    // runtime, when the loader asks for `packs/terrain/extra/fb.png`.
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    );
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "fb", .json = "extra/fb.json", .texture = "extra/fb.png" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };
    try testing.expectError(error.MissingPackAtlas, processOnePack(allocator, entry, &.{}, src_path, target_path));
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/terrain/extra/fb.json", .{}));
}

fn expectMissingOwnResource(res: ResourceDef, stale_rel: ?[]const u8) !void {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // A healthy atlas next to the missing file: the refusal comes before the
    // asset copy, so not even its files reach the target.
    try writeTestFile(tmp.dir, "src/ui/assets/tiles.json",
        \\{ "frames": { "grass.png": { "frame": {} } }, "meta": { "image": "tiles.png" } }
    );
    try writeTestFile(tmp.dir, "src/ui/assets/tiles.png", "PNGDATA");
    try tmp.dir.createDirPath(tio, "target");
    if (stale_rel) |rel| {
        const stale_path = try std.fs.path.join(allocator, &.{ "target/packs/ui", rel });
        defer allocator.free(stale_path);
        try writeTestFile(tmp.dir, stale_path, "STALE");
    }

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/ui", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const resources = [_]ResourceDef{
        .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
        res,
    };
    const manifest = plugin_manifest.PackManifest{
        .name = "ui",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &resources,
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "ui" }, .manifest = manifest };
    try testing.expectError(error.MissingPackResource, processOnePack(allocator, entry, &.{}, src_path, target_path));

    // Raised before anything is written: the stale copy is left as it was and
    // the healthy atlas was neither copied nor staged.
    if (stale_rel) |rel| {
        const stale_path = try std.fs.path.join(allocator, &.{ "target/packs/ui", rel });
        defer allocator.free(stale_path);
        const got = try tmp.dir.readFileAlloc(tio, stale_path, allocator, .limited(1 << 20));
        defer allocator.free(got);
        try testing.expectEqualStrings("STALE", got);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/ui/assets/tiles.json", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(tio, "target/packs/ui/assets/tiles.png", .{}));
}

test "pack .resources: an image missing at the source fails generate instead of shipping its stale target copy (#886)" {
    try expectMissingOwnResource(.{ .name = "cursor", .image = "assets/cursor.png" }, "assets/cursor.png");
}

test "pack .resources: a sound missing at the source fails generate instead of shipping its stale target copy (#886)" {
    try expectMissingOwnResource(.{ .name = "click", .sound = "assets/click.wav" }, "assets/click.wav");
}

test "pack .resources: a font missing at the source fails generate instead of shipping its stale target copy (#886)" {
    try expectMissingOwnResource(.{ .name = "body", .font = "assets/body.ttf" }, "assets/body.ttf");
}

test "pack .resources: an image missing at the source with no earlier copy fails generate, not the runtime load (#886)" {
    try expectMissingOwnResource(.{ .name = "cursor", .image = "extra/cursor.png" }, null);
}

test "pack .resources: a declared image, sound or font that names a directory fails generate (#886)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    const cases = [_]struct { res: ResourceDef, rel: []const u8 }{
        .{ .res = .{ .name = "cursor", .image = "assets/cursor.png" }, .rel = "assets/cursor.png" },
        .{ .res = .{ .name = "click", .sound = "assets/click.wav" }, .rel = "assets/click.wav" },
        .{ .res = .{ .name = "body", .font = "assets/body.ttf" }, .rel = "assets/body.ttf" },
    };
    for (cases) |case| {
        const res = case.res;
        const rel = case.rel;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir_path = try std.fs.path.join(allocator, &.{ "src/ui", rel });
        defer allocator.free(dir_path);
        try tmp.dir.createDirPath(tio, dir_path);
        try tmp.dir.createDirPath(tio, "target");
        const src_path = try tmp.dir.realPathFileAlloc(tio, "src/ui", allocator);
        defer allocator.free(src_path);
        const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
        defer allocator.free(target_path);
        const resources = [_]ResourceDef{res};
        const manifest = plugin_manifest.PackManifest{
            .name = "ui",
            .manifest_version = 1,
            .convention_dirs = .copy_and_scan,
            .resources = &resources,
            .allocator = allocator,
        };
        const entry = PackEntry{ .plugin = .{ .name = "ui" }, .manifest = manifest };
        try testing.expectError(error.MissingPackResource, processOnePack(allocator, entry, &.{}, src_path, target_path));
    }
}

/// Runs `processOnePack` for a pack "ui" whose source is `src/ui`, with
/// `src/shared.png` and `src/shared.json` present next to it (so a path that
/// climbs out of the pack names a file that exists), and expects
/// `PackResourceEscapesPack` (#974). `absolute` swaps the resource's path for
/// the absolute path of `src/shared.png`.
fn expectEscapingResource(res_in: ResourceDef, absolute: bool) !void {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(tio, "src/ui/assets");
    try tmp.dir.createDirPath(tio, "target");
    try writeTestFile(tmp.dir, "src/shared.png", "png");
    try writeTestFile(tmp.dir, "src/shared.json", "{\"frames\":{}}");
    try writeTestFile(tmp.dir, "src/ui/assets/ok.png", "png");
    try writeTestFile(tmp.dir, "src/ui/assets/ok.json", "{\"frames\":{}}");
    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/ui", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);
    const shared_abs = try tmp.dir.realPathFileAlloc(tio, "src/shared.png", allocator);
    defer allocator.free(shared_abs);
    var res = res_in;
    if (absolute) {
        if (res.image.len != 0) res.image = shared_abs;
        if (res.texture.len != 0) res.texture = shared_abs;
    }
    const resources = [_]ResourceDef{res};
    const manifest = plugin_manifest.PackManifest{
        .name = "ui",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &resources,
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "ui" }, .manifest = manifest };
    try testing.expectError(error.PackResourceEscapesPack, processOnePack(allocator, entry, &.{}, src_path, target_path));
    // Refused before anything is written to the target.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(tio, "target/packs", .{}));
}

test "pack .resources: a loose image, sound or font that climbs out of the pack fails generate even if the file exists (#974)" {
    try expectEscapingResource(.{ .name = "shared", .image = "../shared.png" }, false);
    try expectEscapingResource(.{ .name = "shared", .sound = "assets/../../shared.png" }, false);
    try expectEscapingResource(.{ .name = "shared", .font = "../shared.png" }, false);
}

test "pack .resources: a backslash path that climbs out of the pack fails generate on every host (#974)" {
    try expectEscapingResource(.{ .name = "shared", .image = "..\\shared.png" }, false);
    try expectEscapingResource(.{ .name = "shared", .json = "assets/ok.json", .texture = "assets\\..\\..\\shared.png" }, false);
}

test "pack .resources: an absolute image or atlas texture path fails generate (#974)" {
    try expectEscapingResource(.{ .name = "shared", .image = "x" }, true);
    try expectEscapingResource(.{ .name = "shared", .json = "assets/ok.json", .texture = "x" }, true);
}

test "pack .resources: an atlas JSON that climbs out of the pack fails generate (#974)" {
    try expectEscapingResource(.{ .name = "shared", .json = "../shared.json", .texture = "assets/ok.png" }, false);
}

test "pack .resources: present image, sound and font at the source copy through (#886)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "src/ui/assets/cursor.png", "PNG");
    try writeTestFile(tmp.dir, "src/ui/assets/click.wav", "WAV");
    try writeTestFile(tmp.dir, "src/ui/assets/body.ttf", "TTF");
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/ui", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "ui",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "cursor", .image = "assets/cursor.png" },
            .{ .name = "click", .sound = "assets/click.wav" },
            .{ .name = "body", .font = "assets/body.ttf" },
        },
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "ui" }, .manifest = manifest };
    try processOnePack(allocator, entry, &.{}, src_path, target_path);
    for ([_][]const u8{ "cursor.png", "click.wav", "body.ttf" }) |f| {
        const p = try std.fs.path.join(allocator, &.{ "target/packs/ui/assets", f });
        defer allocator.free(p);
        try tmp.dir.access(tio, p, .{});
    }
}

test "generated resource loader for a merged pack atlas compiles under AstGen" {
    const allocator = testing.allocator;
    const game = [_]ResourceDef{};
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{.{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" }},
        .allocator = allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "terrain" }, .manifest = manifest }};

    var merged = try mergePackResources(allocator, &game, &entries);
    defer merged.deinit();

    // Emit the real resource-loader line the codegen would produce for the
    // merged pack atlas, wrap it in a self-contained unit, and run Zig's
    // front-end over it. `@embedFile` is a Sema builtin, so AstGen accepts the
    // reference without the file existing.
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    try resource_loader.emitResourceLoad(&aw.writer, merged.resources[0], .try_style);
    const body = aw.written();

    const unit = try allocator.print(
        \\const G = struct {{
        \\    fn loadAtlasFromMemory(_: *G, _: []const u8, _: []const u8, _: []const u8, _: []const u8) !void {{}}
        \\}};
        \\fn setup(g: *G) !void {{
        \\{s}}}
    , .{body});
    defer allocator.free(unit);
    try expectAstGenOk(allocator, unit);
}

test "autoWireScenes: a scene using a pack prefab preloads its non-lazy atlas" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(tio, "scenes");
    try writeTestFile(tmp.dir, "scenes/main.jsonc",
        \\{ "entities": [ { "prefab": "terrain__tile" } ] }
    );
    const scenes_path = try tmp.dir.realPathFileAlloc(tio, "scenes", allocator);
    defer allocator.free(scenes_path);

    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &.{
            .{ .name = "tiles", .json = "assets/tiles.json", .texture = "assets/tiles.png" },
            .{ .name = "props", .json = "assets/props.json", .texture = "assets/props.png", .lazy = true },
        },
        .allocator = allocator,
    };
    const entries = [_]PackEntry{.{ .plugin = .{ .name = "terrain" }, .manifest = manifest }};

    const empty: []const []const u8 = &.{};
    var manifests = [_]scene_manifest.SceneManifest{.{ .name = "main", .assets = empty }};
    try autoWireScenes(allocator, &manifests, &entries, scenes_path);
    defer for (manifests) |m| {
        for (m.assets) |s| allocator.free(s);
        if (m.assets.len > 0) allocator.free(m.assets);
    };

    // The non-lazy atlas is auto-added; the lazy one stays out (rides streaming).
    try testing.expectEqual(@as(usize, 1), manifests[0].assets.len);
    try testing.expectEqualStrings("terrain__tiles", manifests[0].assets[0]);
}

// ── test helpers ────────────────────────────────────────────────────

const plugin_manifest = @import("plugin_manifest.zig");
const pack_scan = @import("root/pack_scan.zig");
const resource_loader = @import("codegen/blocks/resource_loader.zig");

fn writeTestFile(dir: std.Io.Dir, rel: []const u8, body: []const u8) !void {
    const tio = testing.io;
    if (std.fs.path.dirname(rel)) |sub| try dir.createDirPath(tio, sub);
    var f = try dir.createFile(tio, rel, .{});
    defer f.close(tio);
    try f.writeStreamingAll(tio, body);
}

/// Local copy of the front-end check used across the codegen tests: parse +
/// AstGen `src`, failing on any parse or compile error. Self-contained — does
/// not resolve `@import`/`@embedFile` (those are Sema).
fn expectAstGenOk(allocator: std.mem.Allocator, src: []const u8) !void {
    const src_z = try allocator.dupeSentinel(u8, src, 0);
    defer allocator.free(src_z);
    var ast = try std.zig.Ast.parse(allocator, src_z, .{});
    defer ast.deinit(allocator);
    if (ast.errors.len != 0) return error.AstGenParseError;
    var zir = try std.zig.AstGen.generate(allocator, ast);
    defer zir.deinit(allocator);
    if (zir.hasCompileErrors()) return error.AstGenCompileError;
}

test "pack .resources: every declared file outside assets/ is copied to its repathed target path (#888)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "src/terrain/extra/fb.json",
        \\{ "frames": { "a.png": { "frame": {} } }, "meta": { "image": "fb.png" } }
    );
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.png", "PNG");
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.astc", "ASTC");
    try writeTestFile(tmp.dir, "src/terrain/extra/fb.8x8.astc", "ASTC8");
    try writeTestFile(tmp.dir, "src/terrain/ui/cursor.png", "CURSOR");
    try writeTestFile(tmp.dir, "src/terrain/sfx/step.wav", "WAV");
    try writeTestFile(tmp.dir, "src/terrain/fonts/body.ttf", "TTF");
    try writeTestFile(tmp.dir, "src/terrain/assets/in.png", "IN");
    try tmp.dir.createDirPath(tio, "target");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);

    const resources = [_]ResourceDef{
        .{ .name = "fb", .json = "extra/fb.json", .texture = "extra/fb.png" },
        .{ .name = "cursor", .image = "ui/cursor.png" },
        .{ .name = "step", .sound = "sfx/step.wav" },
        .{ .name = "body", .font = "fonts/body.ttf" },
        .{ .name = "in", .image = "assets/in.png" },
    };
    const manifest = plugin_manifest.PackManifest{
        .name = "terrain",
        .manifest_version = 1,
        .convention_dirs = .copy_and_scan,
        .resources = &resources,
        .allocator = allocator,
    };
    const entry = PackEntry{ .plugin = .{ .name = "terrain" }, .manifest = manifest };

    var merged = try mergePackResources(allocator, &.{}, &.{entry});
    defer merged.deinit();

    try processOnePack(allocator, entry, merged.resources, src_path, target_path);

    // Every merged (repathed) path resolves to a file in the target.
    const copied = [_][]const u8{
        "target/packs/terrain/extra/fb.png",
        "target/packs/terrain/ui/cursor.png",
        "target/packs/terrain/sfx/step.wav",
        "target/packs/terrain/fonts/body.ttf",
        "target/packs/terrain/assets/in.png",
    };
    for (merged.resources) |res| {
        for ([_][]const u8{ res.texture, res.image, res.sound, res.font }) |p| {
            if (p.len == 0) continue;
            const rel = try std.fs.path.join(allocator, &.{ "target", p });
            defer allocator.free(rel);
            _ = try tmp.dir.statFile(tio, rel, .{});
        }
    }
    // The compressed sibling `preferCompressedPackTextures` may pick rides
    // along with its texture.
    const astc = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/extra/fb.astc", allocator, .limited(1 << 20));
    defer allocator.free(astc);
    try testing.expectEqualStrings("ASTC", astc);
    // So does a per-block sibling (#984), and only the ones that exist.
    const astc8 = try tmp.dir.readFileAlloc(tio, "target/packs/terrain/extra/fb.8x8.astc", allocator, .limited(1 << 20));
    defer allocator.free(astc8);
    try testing.expectEqualStrings("ASTC8", astc8);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(tio, "target/packs/terrain/extra/fb.4x4.astc", .{}));
    // No `.rgba` sibling at the source: none is invented.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(tio, "target/packs/terrain/extra/fb.rgba", .{}));

    // An unchanged copy is not rewritten on the next generate (#674). Same
    // pinning as the #800 test; `Dir.setTimestamps` panics on Windows in Zig
    // 0.17.1, so this half is POSIX-only.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const pinned: std.Io.Timestamp = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s };
    for (copied) |rel| try tmp.dir.setTimestamps(tio, rel, .{ .modify_timestamp = .{ .new = pinned } });
    try processOnePack(allocator, entry, merged.resources, src_path, target_path);
    for (copied) |rel| {
        const st = try tmp.dir.statFile(tio, rel, .{});
        testing.expectEqual(pinned.nanoseconds, st.mtime.nanoseconds) catch |err| {
            std.debug.print("rewritten on an unchanged generate: {s}\n", .{rel});
            return err;
        };
    }
}

test "pack .resources: a declared path that climbs out of the pack is never copied outside its target dir (#888)" {
    const allocator = testing.allocator;
    const tio = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeTestFile(tmp.dir, "src/shared.png", "SHARED");
    try writeTestFile(tmp.dir, "src/terrain/keep.txt", "");
    try tmp.dir.createDirPath(tio, "target/packs");

    const src_path = try tmp.dir.realPathFileAlloc(tio, "src/terrain", allocator);
    defer allocator.free(src_path);
    const target_path = try tmp.dir.realPathFileAlloc(tio, "target", allocator);
    defer allocator.free(target_path);
    const dst_base = try std.fs.path.join(allocator, &.{ target_path, "packs", "terrain" });
    defer allocator.free(dst_base);

    const abs_shared = try tmp.dir.realPathFileAlloc(tio, "src/shared.png", allocator);
    defer allocator.free(abs_shared);
    try copyOwnFilesOutsideAssets(allocator, &.{
        .{ .name = "s", .image = "../shared.png" },
        // Windows separators: the native copy would follow `..\` there.
        .{ .name = "w", .image = "..\\shared.png" },
        .{ .name = "a", .image = abs_shared },
    }, src_path, dst_base);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(tio, "target/packs/shared.png", .{}));
    // Nothing was written below the pack's own target dir either.
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(tio, "target/packs/terrain", .{}));
}
