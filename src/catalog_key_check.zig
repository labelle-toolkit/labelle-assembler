//! Generate-time check that every STATIC asset-catalog key a game names
//! is actually registered (labelle-assembler#738).
//!
//! A shader-texture binding resolves its texture by catalog key at
//! runtime (`.texture = .{ .catalog = "fog_mask" }`). Before this pass a
//! misspelled key generated and built clean and only failed on the
//! device, as `AssetNotRegistered`, naming the material rather than the
//! file that authored the bad key. Generate already knows the full
//! registered set — project `.resources` plus the merged, namespaced
//! `<pack>__<name>` pack entries — so a static typo is catchable here.
//!
//! Two sources of static keys are checked, over the game's own
//! `components/` and `scripts/` and over the same dirs of every declared
//! pack's resolved source tree (#803):
//!
//!   1. **Zig literals.** Every `.catalog = "<key>"` string literal,
//!      found with the Zig tokenizer (so comments, line breaks and
//!      multiline strings need no special casing). Escapes are decoded,
//!      and a `++` chain of literals counts as its concatenation. A key
//!      computed at runtime (`.catalog = w.mask`, `"fog" ++ suffix`) is
//!      left to the runtime
//!      `AssetNotRegistered` path, which still guards it. A key the game
//!      or a pack registers itself — the leading string literal of an
//!      `assets.register("<key>", ...)` or `register...FromMemory("<key>",
//!      ...)` call — counts as registered. Generated flow sidecars (a
//!      `.zig` beside its `.flow.jsonc` under the game's `scripts/flows/`)
//!      are skipped: generate rewrites them later. Like component and
//!      script discovery, only regular files are read (no symlinks) and
//!      the legacy `.bridge.zig` is ignored. A source too large to read
//!      fails the check rather than going unchecked.
//!   2. **Component fields that hold a catalog key.** A component opts
//!      its string fields in with a declaration in its struct:
//!
//!          pub const WaterShader = struct {
//!              pub const catalog_keys = .{ "mask", "reflection" };
//!              mask: []const u8 = "reservoir_mask",
//!              ...
//!          };
//!
//!      Read with the Zig parser from the file-stem component struct (the
//!      one decl the registry exposes; a pack component's scene key is the
//!      namespaced `<pack>__<Component>`). Every string value those fields
//!      take in `prefabs/` and `scenes/` — the game's, and each pack's
//!      `prefabs/`, where the pack's own components also go by their bare
//!      local name — is checked (component sites
//!      located by the scene walker `scene_name_lint.collectComponentRefs`,
//!      so opaque payload that happens to reuse a component name is not),
//!      and so is each field's string-literal default in the component.
//!      An entry that names no field of the struct is itself an error.
//!
//! Every unregistered key is reported — file, line, the component/field
//! (or `.catalog` literal) that authored it, and the closest registered
//! key — before generate fails with `error.UnregisteredCatalogKey`.
const std = @import("std");
const config = @import("config.zig");
const asset_validator = @import("asset_validator.zig");
const scanner = @import("scanner.zig");
const scene_name_lint = @import("scene_name_lint.zig");
const i18n_locales = @import("i18n_locales.zig");
const idents = @import("codegen/idents.zig");
const scan = @import("codegen/scan.zig");

pub const Error = error{ UnregisteredCatalogKey, SourceTooLarge, OutOfMemory };

/// `check`'s errors: a source over `max_file_bytes` (named on stderr)
/// cannot be checked, so it fails the check instead of passing it.
pub const CheckError = error{ SourceTooLarge, OutOfMemory };

/// Which authoring construct named the bad key.
pub const Site = union(enum) {
    /// A `.catalog = "<key>"` string literal in a Zig source.
    catalog_literal,
    /// A `<component>.<field>` value in a prefab/scene or the field's
    /// default in the component, where the component lists `field` in
    /// its `catalog_keys`.
    component_field: struct { component: []const u8, field: []const u8 },
    /// A `catalog_keys` entry (the finding's `key`) naming no field of
    /// the component: the opt-in itself is misspelled, so nothing it was
    /// meant to cover would be checked.
    unknown_field: struct { component: []const u8 },
};

/// A declared pack whose source tree is checked like the game's own.
pub const Pack = struct {
    /// The pack's `.plugins` name. Its components register as
    /// `<pack>__<Component>` (the ident-sanitized form).
    name: []const u8,
    /// The pack's resolved source dir (`PackEntry.resolveSrcDir`).
    dir: []const u8,
};

pub const Finding = struct {
    /// Path relative to the game directory, forward slashes. A pack file
    /// outside the game directory (a cached or `local:` pack) is shown
    /// as `<pack dir>/<sub>/...`.
    file: []const u8,
    /// 1-based; 0 when the key's text could not be located.
    line: usize,
    site: Site,
    key: []const u8,
    suggestion: ?[]const u8,
};

/// A component that declares catalog-key fields.
pub const KeyDecl = struct {
    component: []const u8,
    fields: []const []const u8,
    /// String-literal defaults of those fields in the component source,
    /// which apply wherever a prefab/scene omits the field.
    defaults: []const Default = &.{},
    /// `catalog_keys` entries that are not fields of the struct.
    unknown: []const Literal = &.{},
};

pub const Default = struct { field: []const u8, key: []const u8, line: usize };

/// Static keys read from one Zig source.
pub const ZigKeys = struct {
    /// `.catalog = "<key>"` literals.
    catalog: []const Literal,
    /// Leading string argument of asset-registration calls.
    registered: []const []const u8,
};

pub const Literal = struct { key: []const u8, line: usize };

const max_file_bytes = 16 * 1024 * 1024;

/// Run the check over `game_dir` and print every finding. Returns
/// `error.UnregisteredCatalogKey` when at least one key is unregistered.
pub fn validate(
    allocator: std.mem.Allocator,
    game_dir: []const u8,
    resources: []const config.ResourceDef,
    packs: []const Pack,
) Error!void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const findings = try check(arena, game_dir, resources, packs);
    if (findings.len == 0) return;
    for (findings) |f| printFinding(arena, f);
    return error.UnregisteredCatalogKey;
}

/// One source tree the check walks: the game, or a pack.
const Unit = struct {
    /// Display prefix of the unit's files ("" for the game).
    rel: []const u8,
    /// `<pack>__` component-name prefix (null for the game).
    pack: ?[]const u8,
    /// `components/` files first, then `scripts/`.
    zig_files: []const SourceFile,
    component_file_count: usize,
};

/// Collect every unregistered static key under `game_dir` and each pack
/// source tree. All returned memory belongs to `arena`.
pub fn check(
    arena: std.mem.Allocator,
    game_dir: []const u8,
    declared: []const config.ResourceDef,
    packs: []const Pack,
) CheckError![]Finding {
    var findings: std.ArrayList(Finding) = .empty;

    const units = try arena.alloc(Unit, 1 + packs.len);
    for (units, 0..) |*u, i| {
        const dir = if (i == 0) game_dir else packs[i - 1].dir;
        const rel = if (i == 0) "" else try packRel(arena, game_dir, dir);
        var zig_files: std.ArrayList(SourceFile) = .empty;
        try collect(arena, dir, rel, "components", ".zig", false, &zig_files);
        const component_file_count = zig_files.items.len;
        // Flow sidecars exist only under the game's `scripts/flows/`.
        try collect(arena, dir, rel, "scripts", ".zig", i == 0, &zig_files);
        u.* = .{
            .rel = rel,
            .pack = if (i == 0) null else packs[i - 1].name,
            .zig_files = zig_files.items,
            .component_file_count = component_file_count,
        };
    }

    // Registered = declared resources (game + namespaced pack entries) +
    // keys the game's or a pack's own code registers: the catalog is one
    // global table, so a key registered anywhere resolves everywhere.
    var registered: std.ArrayList(config.ResourceDef) = .empty;
    try registered.appendSlice(arena, declared);
    const zig_keys = try arena.alloc([]ZigKeys, units.len);
    for (units, zig_keys) |u, *ks| {
        ks.* = try arena.alloc(ZigKeys, u.zig_files.len);
        for (u.zig_files, ks.*) |f, *k| {
            k.* = try scanZigKeys(arena, f.source);
            for (k.registered) |key| try registered.append(arena, .{ .name = key });
        }
    }
    const resources = registered.items;

    for (units, zig_keys) |u, ks| {
        for (u.zig_files, ks) |f, k| {
            for (k.catalog) |lit| {
                if (isRegistered(lit.key, resources)) continue;
                try findings.append(arena, .{
                    .file = f.rel,
                    .line = lit.line,
                    .site = .catalog_literal,
                    .key = lit.key,
                    .suggestion = try suggest(arena, lit.key, resources),
                });
            }
        }
    }

    // Component declarations come from `components/` only. `local[i]` is
    // unit i's declarations under their bare (pack-local) names, including
    // pack components without opt-ins (no fields) so they shadow the game's.
    var decls: std.ArrayList(KeyDecl) = .empty;
    const local = try arena.alloc([]const KeyDecl, units.len);
    for (units, local) |u, *loc| {
        var unit_decls: std.ArrayList(KeyDecl) = .empty;
        try collectDecls(arena, u, resources, &unit_decls, &decls, &findings);
        loc.* = unit_decls.items;
    }

    if (decls.items.len == 0) return findings.items;

    // The game's prefabs and scenes see every component under its
    // registry name (pack components namespaced).
    var json_files: std.ArrayList(SourceFile) = .empty;
    try collect(arena, game_dir, "", "prefabs", ".jsonc", false, &json_files);
    try collect(arena, game_dir, "", "scenes", ".jsonc", false, &json_files);
    for (json_files.items) |f| {
        try checkJsonSource(arena, f.rel, f.source, decls.items, resources, &findings);
    }

    // A pack's prefabs name its own components by their bare local name
    // (generate rewrites them to `<pack>__<Name>` in the copy), so those
    // come first; namespaced names resolve as in the game.
    for (units[1..], local[1..], packs) |u, loc, p| {
        const pack_decls = try std.mem.concat(arena, KeyDecl, &.{ loc, decls.items });
        var pack_json: std.ArrayList(SourceFile) = .empty;
        try collect(arena, p.dir, u.rel, "prefabs", ".jsonc", false, &pack_json);
        for (pack_json.items) |f| {
            try checkJsonSource(arena, f.rel, f.source, pack_decls, resources, &findings);
        }
    }
    return findings.items;
}

/// Parse unit `u`'s component declarations: append each (under its
/// registry name) to `all` and (under its local name) to `local`, and
/// report misspelled opt-ins and unregistered defaults.
fn collectDecls(
    arena: std.mem.Allocator,
    u: Unit,
    resources: []const config.ResourceDef,
    local: *std.ArrayList(KeyDecl),
    all: *std.ArrayList(KeyDecl),
    findings: *std.ArrayList(Finding),
) error{OutOfMemory}!void {
    for (u.zig_files[0..u.component_file_count]) |f| {
        // The registry exposes only the file-stem Pascal decl
        // (`components/<path>.zig` -> `pathToPascal(<path>)`).
        var buf: [128]u8 = undefined;
        const stem = idents.pathToPascal(f.inner, &buf);
        const name = try arena.dupe(u8, stem);
        const local_decl = (try parseKeyDecls(arena, f.source, name)) orelse {
            // A pack component without opt-ins still shadows a same-named
            // game component in the pack's prefabs (generate rewrites the
            // bare name to `<pack>__<Name>`), so record it with no fields.
            if (u.pack != null) try local.append(arena, .{ .component = name, .fields = &.{} });
            continue;
        };
        try local.append(arena, local_decl);
        var decl = local_decl;
        if (u.pack) |pack_name| {
            var prefix_buf: [128]u8 = undefined;
            const prefix = scan.packNamespacePrefix(pack_name, &prefix_buf);
            decl.component = try arena.print("{s}__{s}", .{ prefix, stem });
        }
        try all.append(arena, decl);
        for (decl.unknown) |entry| {
            try findings.append(arena, .{
                .file = f.rel,
                .line = entry.line,
                .site = .{ .unknown_field = .{ .component = decl.component } },
                .key = entry.key,
                .suggestion = null,
            });
        }
        for (decl.defaults) |d| {
            if (isRegistered(d.key, resources)) continue;
            try findings.append(arena, .{
                .file = f.rel,
                .line = d.line,
                .site = .{ .component_field = .{ .component = decl.component, .field = d.field } },
                .key = d.key,
                .suggestion = try suggest(arena, d.key, resources),
            });
        }
    }
}

/// Display prefix for a pack's files: game-relative when the pack lives
/// under the game directory (`packs/...`), else the pack dir itself. A
/// trailing separator on `game_dir` (`--project-root ./proj/`) is ignored.
fn packRel(arena: std.mem.Allocator, game_dir_in: []const u8, dir: []const u8) error{OutOfMemory}![]const u8 {
    const trimmed = std.mem.trimEnd(u8, game_dir_in, "/\\");
    const game_dir = if (trimmed.len == 0) game_dir_in[0..@min(game_dir_in.len, 1)] else trimmed;
    const inside = dir.len > game_dir.len + 1 and std.mem.startsWith(u8, dir, game_dir) and
        std.fs.path.isSep(dir[game_dir.len]);
    const rel = if (inside) dir[game_dir.len + 1 ..] else dir;
    const out = try arena.dupe(u8, std.mem.trimEnd(u8, rel, "/\\"));
    std.mem.replaceScalar(u8, out, '\\', '/');
    return out;
}

/// Check one prefab/scene source against the component declarations.
/// Each component site the scene walker reports is parsed on its own; a
/// site that is not a parseable object is skipped (the scene/prefab
/// parsers own that error).
pub fn checkJsonSource(
    arena: std.mem.Allocator,
    rel: []const u8,
    source: []const u8,
    decls: []const KeyDecl,
    resources: []const config.ResourceDef,
    findings: *std.ArrayList(Finding),
) error{OutOfMemory}!void {
    const refs = scene_name_lint.collectComponentRefs(arena, source) catch return error.OutOfMemory;
    for (refs) |ref| {
        // A key spelled with JSON escapes (`"WaterShader"`) names the
        // same component once decoded.
        const name = if (std.mem.indexOfScalar(u8, ref.name, '\\') == null)
            ref.name
        else
            std.json.parseFromSliceLeaky([]const u8, arena, source[ref.offset - 1 .. ref.offset + ref.name.len + 1], .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
        const decl = findDecl(decls, name) orelse continue;
        const span = componentObject(source, ref.offset + ref.name.len) orelse continue;
        const body = source[span[0]..span[1]];
        const stripped = try i18n_locales.stripJsonc(arena, body);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, stripped.text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (parsed != .object) continue;
        for (decl.fields) |field| {
            const v = parsed.object.get(field) orelse continue;
            if (v != .string) continue;
            if (isRegistered(v.string, resources)) continue;
            const at = quotedOffset(body, v.string);
            try findings.append(arena, .{
                .file = rel,
                .line = if (at) |o| scene_name_lint.locOf(source, span[0] + o).line else 0,
                .site = .{ .component_field = .{ .component = decl.component, .field = field } },
                .key = v.string,
                .suggestion = try suggest(arena, v.string, resources),
            });
        }
    }
}

/// `[start, end)` of the `{ ... }` object that is the value of the key
/// whose content ends at `name_end` (the key's closing quote), or null
/// when the value is not an object. String- and comment-aware.
fn componentObject(src: []const u8, name_end: usize) ?[2]usize {
    var i = skipJsonTrivia(src, name_end + 1);
    if (i >= src.len or src[i] != ':') return null;
    i = skipJsonTrivia(src, i + 1);
    if (i >= src.len or src[i] != '{') return null;
    const start = i;
    var depth: usize = 0;
    while (i < src.len) : (i += 1) {
        switch (src[i]) {
            '"' => {
                i += 1;
                while (i < src.len and src[i] != '"') : (i += 1) {
                    if (src[i] == '\\') i += 1;
                }
            },
            '/' => if (i + 1 < src.len and (src[i + 1] == '/' or src[i + 1] == '*')) {
                i = skipJsonTrivia(src, i) - 1;
            },
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return .{ start, i + 1 };
            },
            else => {},
        }
    }
    return null;
}

/// Index of the first non-whitespace, non-comment byte at or after `from`.
fn skipJsonTrivia(src: []const u8, from: usize) usize {
    var i = from;
    while (i < src.len) {
        if (std.ascii.isWhitespace(src[i])) {
            i += 1;
        } else if (std.mem.startsWith(u8, src[i..], "//")) {
            i = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        } else if (std.mem.startsWith(u8, src[i..], "/*")) {
            i = if (std.mem.indexOfPos(u8, src, i + 2, "*/")) |p| p + 2 else src.len;
        } else break;
    }
    return i;
}

/// Offset of the first `"<key>"` in `src`, or null.
fn quotedOffset(src: []const u8, key: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, src, i, key)) |at| {
        i = at + 1;
        if (at == 0 or src[at - 1] != '"') continue;
        const end = at + key.len;
        if (end >= src.len or src[end] != '"') continue;
        return at;
    }
    return null;
}

fn findDecl(decls: []const KeyDecl, component: []const u8) ?KeyDecl {
    for (decls) |d| if (std.mem.eql(u8, d.component, component)) return d;
    return null;
}

pub fn isRegistered(key: []const u8, resources: []const config.ResourceDef) bool {
    for (resources) |r| if (std.mem.eql(u8, r.name, key)) return true;
    return false;
}

/// Closest registered key: the edit-distance match `validateSceneAssets`
/// uses, else the longest registered key that is a prefix of `key` or
/// that `key` is a prefix of (catches `reservoir_mask_MISSING`, whose
/// edit distance is too large for a Levenshtein hint).
pub fn suggest(
    arena: std.mem.Allocator,
    key: []const u8,
    resources: []const config.ResourceDef,
) error{OutOfMemory}!?[]const u8 {
    if (try asset_validator.closestResource(arena, key, resources, asset_validator.SUGGESTION_THRESHOLD)) |s| return s;
    var best: ?[]const u8 = null;
    for (resources) |r| {
        if (r.name.len < 3 or key.len < 3) continue;
        if (!std.mem.startsWith(u8, key, r.name) and !std.mem.startsWith(u8, r.name, key)) continue;
        if (best == null or r.name.len > best.?.len) best = r.name;
    }
    return best;
}

// ── Zig sources ────────────────────────────────────────────────────────

/// Token-level scan of one Zig source for `.catalog = "<key>"` literals
/// and asset-registration calls. Comments, whitespace and line breaks are
/// the tokenizer's business. The key is the whole operand: a literal (or
/// `++` chain of literals) followed by anything but `,` `)` `}` `;` is
/// part of a larger expression and left to runtime.
///
/// Only the asset catalog's own registration shapes count as registering
/// a key: `assets.register("<key>", ...)` and the engine's
/// `register...FromMemory("<key>", ...)` shims. Any other `register...`
/// (scenes, hooks, ...) does not populate the catalog.
pub fn scanZigKeys(arena: std.mem.Allocator, src: []const u8) error{OutOfMemory}!ZigKeys {
    const src_z = try arena.dupeSentinel(u8, src, 0);
    var catalog: std.ArrayList(Literal) = .empty;
    var registered: std.ArrayList([]const u8) = .empty;

    // The four tokens before `cur`, oldest first.
    var w: [4]std.zig.Token = undefined;
    var seen: usize = 0;
    var tok = std.zig.Tokenizer.init(src_z);
    while (true) {
        const cur = tok.next();
        if (cur.tag == .eof) break;
        if (cur.tag == .string_literal and seen >= 4) key: {
            // `.catalog = "<key>"`
            const is_catalog = w[1].tag == .period and isIdent(src, w[2], "catalog") and w[3].tag == .equal;
            // `assets.register("<key>"` / `register...FromMemory("<key>"`
            const is_register = w[3].tag == .l_paren and w[2].tag == .identifier and blk: {
                const callee = src[w[2].loc.start..w[2].loc.end];
                const asset_register = std.mem.eql(u8, callee, "register") and
                    w[1].tag == .period and isIdent(src, w[0], "assets");
                const from_memory = std.mem.startsWith(u8, callee, "register") and
                    std.mem.endsWith(u8, callee, "FromMemory");
                break :blk asset_register or from_memory;
            };
            if (!is_catalog and !is_register) break :key;
            var look = tok;
            const key = (try wholeOperand(arena, src, cur, &look)) orelse break :key;
            if (is_catalog) try catalog.append(arena, .{ .key = key, .line = lineAt(src, cur.loc.start) });
            if (is_register) try registered.append(arena, key);
        }
        w = .{ w[1], w[2], w[3], cur };
        seen += 1;
    }
    return .{ .catalog = catalog.items, .registered = registered.items };
}

/// The string value of the operand starting at the string literal
/// `first`: its decoded contents, concatenated over a `"a" ++ "b"` chain,
/// when the operand ends there. Null when the literal is part of a larger
/// expression (`"a" ++ x`, `"a"[0..1]`) or does not decode. `look` is a
/// copy of the tokenizer positioned after `first`.
fn wholeOperand(arena: std.mem.Allocator, src: []const u8, first: std.zig.Token, look: *std.zig.Tokenizer) error{OutOfMemory}!?[]const u8 {
    var out: []const u8 = (try decodeString(arena, src[first.loc.start..first.loc.end])) orelse return null;
    while (true) {
        switch (look.next().tag) {
            .comma, .r_paren, .r_brace, .semicolon => return out,
            .plus_plus => {
                const t = look.next();
                if (t.tag != .string_literal) return null;
                const part = (try decodeString(arena, src[t.loc.start..t.loc.end])) orelse return null;
                out = try std.mem.concat(arena, u8, &.{ out, part });
            },
            else => return null,
        }
    }
}

fn isIdent(src: []const u8, t: std.zig.Token, name: []const u8) bool {
    return t.tag == .identifier and std.mem.eql(u8, src[t.loc.start..t.loc.end], name);
}

/// The root-level `const <component> = struct { ... }` of a component
/// file, if it declares `pub const catalog_keys = .{ "a", "b" };` as a
/// direct member: its fields, their string-literal defaults, and any
/// entry that is not one of its fields. Other root declarations (helper
/// structs) are ignored: the registry exposes only the file-stem decl.
/// A source that does not parse yields null (the Zig build reports it).
pub fn parseKeyDecls(arena: std.mem.Allocator, src: []const u8, component: []const u8) error{OutOfMemory}!?KeyDecl {
    const src_z = try arena.dupeSentinel(u8, src, 0);
    var ast = try std.zig.Ast.parse(arena, src_z, .{});
    if (ast.errors.len > 0) return null;

    for (ast.rootDecls()) |decl| {
        const vd = ast.fullVarDecl(decl) orelse continue;
        const decl_name = (try identName(arena, ast.tokenSlice(vd.ast.mut_token + 1))) orelse continue;
        if (!std.mem.eql(u8, decl_name, component)) continue;
        const init_node = vd.ast.init_node.unwrap() orelse return null;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const container = ast.fullContainerDecl(&buf, init_node) orelse return null;
        if (ast.tokenTag(container.ast.main_token) != .keyword_struct) return null;

        var keys: ?[]const Literal = null;
        var field_names: std.ArrayList([]const u8) = .empty;
        var lits: std.ArrayList(Default) = .empty;
        for (container.ast.members) |m| {
            if (ast.fullVarDecl(m)) |mvd| {
                const member_name = (try identName(arena, ast.tokenSlice(mvd.ast.mut_token + 1))) orelse continue;
                if (!std.mem.eql(u8, member_name, "catalog_keys")) continue;
                const list = mvd.ast.init_node.unwrap() orelse continue;
                keys = try stringElements(arena, &ast, src, list);
            } else if (ast.fullContainerField(m)) |field| {
                if (field.ast.tuple_like) continue;
                // `@"type": []const u8` is the field `type`.
                const field_name = (try identName(arena, ast.tokenSlice(field.ast.main_token))) orelse continue;
                try field_names.append(arena, field_name);
                const value = field.ast.value_expr.unwrap() orelse continue;
                if (ast.nodeTag(value) != .string_literal) continue;
                const tok_i = ast.nodeMainToken(value);
                const key = (try decodeString(arena, ast.tokenSlice(tok_i))) orelse continue;
                try lits.append(arena, .{ .field = field_name, .key = key, .line = lineAt(src, ast.tokenStart(tok_i)) });
            }
        }
        const entries = keys orelse return null;
        var fields: std.ArrayList([]const u8) = .empty;
        var unknown: std.ArrayList(Literal) = .empty;
        var defaults: std.ArrayList(Default) = .empty;
        for (entries) |e| {
            if (!contains(field_names.items, e.key)) {
                try unknown.append(arena, e);
                continue;
            }
            try fields.append(arena, e.key);
            for (lits.items) |d| if (std.mem.eql(u8, d.field, e.key)) try defaults.append(arena, d);
        }
        return .{ .component = component, .fields = fields.items, .defaults = defaults.items, .unknown = unknown.items };
    }
    return null;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// The string-literal elements (with lines) of an anonymous list
/// `.{ "a", "b" }`.
fn stringElements(arena: std.mem.Allocator, ast: *const std.zig.Ast, src: []const u8, node: std.zig.Ast.Node.Index) error{OutOfMemory}![]const Literal {
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const list = ast.fullArrayInit(&buf, node) orelse return &.{};
    var out: std.ArrayList(Literal) = .empty;
    for (list.ast.elements) |el| {
        if (ast.nodeTag(el) != .string_literal) continue;
        const tok_i = ast.nodeMainToken(el);
        const s = (try decodeString(arena, ast.tokenSlice(tok_i))) orelse continue;
        try out.append(arena, .{ .key = s, .line = lineAt(src, ast.tokenStart(tok_i)) });
    }
    return out.items;
}

/// Decoded contents of a `"..."` string-literal token (escapes such as
/// `\x78` resolved), or null when it is not one or does not decode (the
/// Zig build reports a bad escape).
fn decodeString(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return null;
    const inner = text[1 .. text.len - 1];
    if (std.mem.indexOfScalar(u8, inner, '\\') == null) return inner;
    return std.zig.string_literal.parseAlloc(arena, text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return null,
    };
}

/// An identifier token's name: `@"type"` is `type`.
fn identName(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (std.mem.startsWith(u8, text, "@\"")) return decodeString(arena, text[1..]);
    return text;
}

fn lineAt(src: []const u8, pos: usize) usize {
    return std.mem.count(u8, src[0..pos], "\n") + 1;
}

// ── File collection & output ───────────────────────────────────────────

const SourceFile = struct {
    /// Display path (`<root rel>/<sub>/<path>`).
    rel: []const u8,
    source: []const u8,
    /// Path below `<sub>/` (the component stem source).
    inner: []const u8 = "",
};

/// Read every `*<ext>` file under `<root>/<sub>` (recursively), in a
/// stable sorted order, shown as `<root_rel>/<sub>/...` (`<sub>/...` for
/// an empty `root_rel`). A missing directory contributes nothing. With
/// `flow_sidecars`, a `.zig` beside its `.flow.jsonc` under
/// `<sub>/flows/` is skipped.
fn collect(
    arena: std.mem.Allocator,
    root: []const u8,
    root_rel: []const u8,
    sub: []const u8,
    ext: []const u8,
    flow_sidecars: bool,
    out: *std.ArrayList(SourceFile),
) CheckError!void {
    const abs = try std.fs.path.join(arena, &.{ root, sub });
    const rel = if (root_rel.len == 0) sub else try arena.print("{s}/{s}", .{ root_rel, sub });
    const flows_rel: ?[]const u8 = if (flow_sidecars) try arena.print("{s}/flows/", .{rel}) else null;
    const start = out.items.len;
    try collectDir(arena, abs, rel, ext, flows_rel, out);
    for (out.items[start..]) |*f| f.inner = f.rel[rel.len + 1 ..];
    std.mem.sort(SourceFile, out.items[start..], {}, struct {
        fn lt(_: void, a: SourceFile, b: SourceFile) bool {
            return std.mem.lessThan(u8, a.rel, b.rel);
        }
    }.lt);
}

fn collectDir(
    arena: std.mem.Allocator,
    abs: []const u8,
    rel: []const u8,
    ext: []const u8,
    flows_rel: ?[]const u8,
    out: *std.ArrayList(SourceFile),
) CheckError!void {
    const io = config.globalIo();
    var dir = std.Io.Dir.cwd().openDir(io, abs, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        // Caches, vendored trees and nested repositories are not game
        // source (the same prune the component/script scanners apply).
        if (entry.kind == .directory and scanner.isSkippableDir(dir, entry.name)) continue;
        // The legacy bridge file is never discovered as a component or
        // script (`scanner.scanRecursive`), nor copied for a pack.
        if (std.mem.eql(u8, entry.name, ".bridge.zig")) continue;
        const child_abs = try std.fs.path.join(arena, &.{ abs, entry.name });
        const child_rel = try arena.print("{s}/{s}", .{ rel, entry.name });
        switch (entry.kind) {
            .directory => try collectDir(arena, child_abs, child_rel, ext, flows_rel, out),
            // Regular files only: discovery (`scanner.scanRecursive`,
            // `ScriptScanner`) admits no symlinked entry either.
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ext)) continue;
                // A flow's generated `.zig` sidecar is rewritten from its
                // `.flow.jsonc` later in generate; checking the stale copy
                // would reject a key the edited flow no longer uses. Flows
                // live only under the game's `scripts/flows/`.
                if (flows_rel != null and std.mem.startsWith(u8, child_rel, flows_rel.?)) {
                    const flow = try arena.print("{s}.flow.jsonc", .{entry.name[0 .. entry.name.len - ".zig".len]});
                    if (dir.access(io, flow, .{})) |_| continue else |_| {}
                }
                const source = std.Io.Dir.cwd().readFileAlloc(io, child_abs, arena, .limited(max_file_bytes)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Fail closed: an unread source would pass unchecked.
                    error.StreamTooLong => {
                        const msg = arena.print(
                            "labelle-assembler: {s}: larger than the {d} MiB the catalog-key check reads, so its catalog keys cannot be checked.\n",
                            .{ child_rel, max_file_bytes / (1024 * 1024) },
                        ) catch return error.OutOfMemory;
                        std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
                        return error.SourceTooLarge;
                    },
                    else => continue,
                };
                try out.append(arena, .{ .rel = child_rel, .source = source });
            },
            else => {},
        }
    }
}

fn printFinding(arena: std.mem.Allocator, f: Finding) void {
    const what = switch (f.site) {
        .catalog_literal => arena.print("`.catalog = \"{s}\"`", .{f.key}),
        .component_field => |c| arena.print("{s}.{s} = \"{s}\"", .{ c.component, c.field, f.key }),
        .unknown_field => |c| {
            const msg = arena.print(
                "labelle-assembler: {s}:{d}: {s}.catalog_keys lists '{s}', which is not a field of {s}; nothing it names would be checked.\n",
                .{ f.file, f.line, c.component, f.key, c.component },
            ) catch return;
            std.Io.File.stderr().writeStreamingAll(config.globalIo(), msg) catch {};
            return;
        },
    } catch return;
    const hint = if (f.suggestion) |s|
        arena.print("  Did you mean '{s}'?\n", .{s}) catch return
    else
        "  No close match among registered keys.\n";
    const msg = arena.print(
        "labelle-assembler: {s}:{d}: {s} names catalog key '{s}', which is not registered.\n{s}" ++
            "  Registered keys are project.labelle's `.resources` names (plus pack resources, namespaced `<pack>__<name>`).\n",
        .{ f.file, f.line, what, f.key, hint },
    ) catch return;
    std.Io.File.stderr().writeStreamingAll(config.globalIo(), msg) catch {};
}

test {
    _ = @import("catalog_key_check_test.zig");
}

test "packRel: game-relative with or without a trailing separator on game_dir" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("packs/water-fx", try packRel(arena, "/g", "/g/packs/water-fx"));
    try std.testing.expectEqualStrings("packs/water-fx", try packRel(arena, "/g/", "/g/packs/water-fx"));
    try std.testing.expectEqualStrings("/elsewhere/water-fx", try packRel(arena, "/g/", "/elsewhere/water-fx/"));
}
