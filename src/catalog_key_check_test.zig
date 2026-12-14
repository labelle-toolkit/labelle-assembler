//! Tests for `catalog_key_check.zig` (labelle-assembler#738).
const std = @import("std");
const config = @import("config.zig");
const ck = @import("catalog_key_check.zig");

const testing = std.testing;

const test_resources = [_]config.ResourceDef{
    .{ .name = "fog_mask" },
    .{ .name = "reservoir_mask" },
    .{ .name = "reservoir_reflection" },
    .{ .name = "sky__clouds" },
};

test "scanZigKeys: .catalog literals with lines; comments, runtime keys and look-alikes skipped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\const a = .{ .name = "s", .texture = .{ .catalog = "fog_mask" } };
        \\// .texture = .{ .catalog = "commented_out" },
        \\const b = .{ .catalog = w.mask };
        \\const c = .{ .catalog="fog_maks" }; // .catalog = "trailing_comment"
        \\const eq = x.catalog == "cmp";
        \\const d = .{ .catalogue = "other_field" };
        \\const q = '"'; const e = .{ .catalog = "reservoir_mask" };
        \\const m =
        \\    \\ .catalog = "inside_multiline_string"
        \\;
        \\const split = .{
        \\    .catalog =
        \\        "split_key",
        \\};
    ;
    const keys = try ck.scanZigKeys(arena.allocator(), src);
    try testing.expectEqual(@as(usize, 4), keys.catalog.len);
    try testing.expectEqualStrings("fog_mask", keys.catalog[0].key);
    try testing.expectEqual(@as(usize, 1), keys.catalog[0].line);
    try testing.expectEqualStrings("fog_maks", keys.catalog[1].key);
    try testing.expectEqual(@as(usize, 4), keys.catalog[1].line);
    try testing.expectEqualStrings("reservoir_mask", keys.catalog[2].key);
    try testing.expectEqual(@as(usize, 7), keys.catalog[2].line);
    try testing.expectEqualStrings("split_key", keys.catalog[3].key);
    try testing.expectEqual(@as(usize, 13), keys.catalog[3].line);
    try testing.expectEqual(@as(usize, 0), keys.registered.len);
}

test "scanZigKeys: only asset-registration calls register a key, any spacing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\try g.assets.register("runtime_mask", .image, bytes);
        \\try g.registerImageFromMemory (
        \\    "other_mask", bytes);
        \\r.registerCatalogTexture(handle, tex);
        \\g.registerSceneSimple("fog_mask", loader);
        \\hooks.register("not_an_asset");
        \\// assets.register("commented")
        \\unregisterImageFromMemory("not_a_registration");
    ;
    const keys = try ck.scanZigKeys(arena.allocator(), src);
    try testing.expectEqual(@as(usize, 2), keys.registered.len);
    try testing.expectEqualStrings("runtime_mask", keys.registered[0]);
    try testing.expectEqualStrings("other_mask", keys.registered[1]);
}

test "parseKeyDecls: catalog_keys and defaults of the file-stem component only" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\const std = @import("std");
        \\pub const Helper = struct {
        \\    pub const catalog_keys = .{"mask"};
        \\    mask: []const u8 = "helper_MISSING",
        \\};
        \\pub const WaterShader = struct {
        \\    // pub const catalog_keys = .{ "commented" };
        \\    pub const Tuning = struct { mask: []const u8 = "nested_default" };
        \\    pub fn f(self: @This()) void { _ = self; }
        \\    pub const catalog_keys = .{ "mask", "reflection" };
        \\    mask: []const u8 =
        \\        "reservoir_mask",
        \\    reflection: []const u8 = default_reflection,
        \\};
        \\const default_reflection = "x";
    ;
    const decl = (try ck.parseKeyDecls(arena.allocator(), src, "WaterShader")).?;
    try testing.expectEqualStrings("WaterShader", decl.component);
    try testing.expectEqual(@as(usize, 2), decl.fields.len);
    try testing.expectEqualStrings("mask", decl.fields[0]);
    try testing.expectEqualStrings("reflection", decl.fields[1]);
    try testing.expectEqual(@as(usize, 0), decl.unknown.len);
    // Only the OUTER `mask` has a literal default (not Tuning's or Helper's).
    try testing.expectEqual(@as(usize, 1), decl.defaults.len);
    try testing.expectEqualStrings("reservoir_mask", decl.defaults[0].key);
    try testing.expectEqual(@as(usize, 12), decl.defaults[0].line);
}

test "parseKeyDecls: an entry naming no field is reported as unknown" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\pub const WaterShader = struct {
        \\    pub const catalog_keys = .{
        \\        "maks",
        \\    };
        \\    mask: []const u8 = "reservoir_mask",
        \\};
    ;
    const decl = (try ck.parseKeyDecls(arena.allocator(), src, "WaterShader")).?;
    try testing.expectEqual(@as(usize, 0), decl.fields.len);
    try testing.expectEqual(@as(usize, 1), decl.unknown.len);
    try testing.expectEqualStrings("maks", decl.unknown[0].key);
    try testing.expectEqual(@as(usize, 3), decl.unknown[0].line);
}

test "parseKeyDecls: no declaration, other component, or unparseable source yields null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try ck.parseKeyDecls(a, "pub const A = struct { x: u8 = 0 };", "A")) == null);
    try testing.expect((try ck.parseKeyDecls(a, "pub const A = struct { pub const catalog_keys = .{\"x\"}; x: []const u8 };", "B")) == null);
    try testing.expect((try ck.parseKeyDecls(a, "pub const A = struct { pub const catalog_keys = .{\"m\"} ", "A")) == null);
}

test "suggest: edit distance first, prefix fallback for long suffixes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("fog_mask", (try ck.suggest(a, "fog_maks", &test_resources)).?);
    try testing.expectEqualStrings("reservoir_mask", (try ck.suggest(a, "reservoir_mask_MISSING", &test_resources)).?);
    try testing.expect((try ck.suggest(a, "zzzzzzzzzz", &test_resources)) == null);
}

const water_decl = [_]ck.KeyDecl{.{ .component = "WaterShader", .fields = &.{ "mask", "reflection" } }};

test "checkJsonSource: typo'd prefab binding reported with component, field, line, hint (JSONC)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Comments and trailing commas: the JSONC the scene parser accepts.
    const src =
        \\// reservoir
        \\{
        \\  "Position": { "x": 1, },
        \\  "WaterShader": {
        \\    /* bound in 20_shader_effects.zig */
        \\    "mask": "reservoir_mask_MISSING",
        \\    "reflection": "reservoir_reflection",
        \\  },
        \\}
    ;
    var findings: std.ArrayList(ck.Finding) = .empty;
    try ck.checkJsonSource(a, "prefabs/reservoir.jsonc", src, &water_decl, &test_resources, &findings);
    try testing.expectEqual(@as(usize, 1), findings.items.len);
    const f = findings.items[0];
    try testing.expectEqualStrings("prefabs/reservoir.jsonc", f.file);
    try testing.expectEqual(@as(usize, 6), f.line);
    try testing.expectEqualStrings("reservoir_mask_MISSING", f.key);
    try testing.expectEqualStrings("WaterShader", f.site.component_field.component);
    try testing.expectEqualStrings("mask", f.site.component_field.field);
    try testing.expectEqualStrings("reservoir_mask", f.suggestion.?);
}

test "checkJsonSource: scene component maps are checked, payload reusing the name is not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\{ "entities": [
        \\  { "prefab": "reservoir", "components": { "WaterShader": { "mask": "sky__clouds" } } },
        \\  { "components": { "Config": { "WaterShader": { "mask": "ordinary_value" } } } },
        \\  { "components": { "WaterShader": { "reflection": "reservoir_reflect" } } },
        \\  { "components": { "WaterShader": { "mask": "escaped_MISSING" } } }
        \\] }
    ;
    var findings: std.ArrayList(ck.Finding) = .empty;
    try ck.checkJsonSource(a, "scenes/main.jsonc", src, &water_decl, &test_resources, &findings);
    // The real component sites with a typo (one spelled with a JSON
    // escape); `Config`'s payload is opaque.
    try testing.expectEqual(@as(usize, 2), findings.items.len);
    try testing.expectEqualStrings("reservoir_reflect", findings.items[0].key);
    try testing.expectEqual(@as(usize, 4), findings.items[0].line);
    try testing.expectEqualStrings("escaped_MISSING", findings.items[1].key);
    try testing.expectEqualStrings("WaterShader", findings.items[1].site.component_field.component);
    try testing.expectEqual(@as(usize, 5), findings.items[1].line);
}

fn writeTree(dir: std.Io.Dir, files: []const [2][]const u8) !void {
    const io = config.globalIo();
    for (files) |f| {
        if (std.fs.path.dirname(f[0])) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    }
}

const fixture_component =
    \\pub const WaterShader = struct {
    \\    pub const catalog_keys = .{ "mask" };
    \\    mask: []const u8 = "reservoir_mask",
    \\};
;

test "check: a game with only registered keys produces no findings" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{ "components/water_shader.zig", fixture_component },
        .{ "scripts/playing/fx.zig", "const t = .{ .catalog = \"fog_mask\" };\n" },
        // A key the game registers from code is bound at runtime by design.
        .{ "scripts/playing/runtime.zig", "try g.assets.register(\"runtime_mask\", .image, b);\nconst u = .{ .catalog = \"runtime_mask\" };\n" },
        // Vendored trees are not game source.
        .{ "scripts/node_modules/pkg/x.zig", "const v = .{ .catalog = \"vendored_MISSING\" };\n" },
        .{ "prefabs/reservoir.jsonc", "{ \"WaterShader\": { \"mask\": \"reservoir_mask\" } }\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", arena.allocator());
    const findings = try ck.check(arena.allocator(), game_dir, &test_resources, &.{});
    try testing.expectEqual(@as(usize, 0), findings.len);
    try ck.validate(testing.allocator, game_dir, &test_resources, &.{});
}

test "check: dot-prefixed sources are scanned; flow sidecars and misspelled opt-ins handled" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{
            "components/water_shader.zig",
            \\pub const WaterShader = struct {
            \\    pub const catalog_keys = .{ "maks" };
            \\    mask: []const u8 = "reservoir_mask",
            \\};
        },
        // Compiled like any other script, so checked.
        .{ "scripts/.effects/fx.zig", "const t = .{ .catalog = \"dot_MISSING\" };\n" },
        // Generated from the flow later in generate: skipped.
        .{ "scripts/flows/intro.zig", "const t = .{ .catalog = \"stale_MISSING\" };\n" },
        .{ "scripts/flows/intro.flow.jsonc", "{}\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", arena.allocator());
    const findings = try ck.check(arena.allocator(), game_dir, &test_resources, &.{});
    try testing.expectEqual(@as(usize, 2), findings.len);
    try testing.expectEqualStrings("scripts/.effects/fx.zig", findings[0].file);
    try testing.expectEqualStrings("dot_MISSING", findings[0].key);
    try testing.expectEqualStrings("components/water_shader.zig", findings[1].file);
    try testing.expectEqualStrings("WaterShader", findings[1].site.unknown_field.component);
    try testing.expectEqualStrings("maks", findings[1].key);
    try testing.expectEqual(@as(usize, 2), findings[1].line);
}

test "check: typo'd keys in a script literal and a prefab field are both reported" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{ "components/water_shader.zig", fixture_component },
        .{ "scripts/playing/fx.zig", "const ok = 1;\nconst t = .{ .catalog = \"fog_mask_MISSING\" };\n" },
        .{ "prefabs/reservoir.jsonc", "{ \"WaterShader\": { \"mask\": \"reservoir_mask_MISSING\" } }\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", arena.allocator());
    const findings = try ck.check(arena.allocator(), game_dir, &test_resources, &.{});
    try testing.expectEqual(@as(usize, 2), findings.len);

    try testing.expectEqualStrings("scripts/playing/fx.zig", findings[0].file);
    try testing.expectEqual(@as(usize, 2), findings[0].line);
    try testing.expect(findings[0].site == .catalog_literal);
    try testing.expectEqualStrings("fog_mask_MISSING", findings[0].key);
    try testing.expectEqualStrings("fog_mask", findings[0].suggestion.?);

    try testing.expectEqualStrings("prefabs/reservoir.jsonc", findings[1].file);
    try testing.expect(findings[1].site == .component_field);
    try testing.expectEqualStrings("reservoir_mask_MISSING", findings[1].key);

    try testing.expectError(error.UnregisteredCatalogKey, ck.validate(testing.allocator, game_dir, &test_resources, &.{}));
}

test "check: a typo'd component default is reported against the component file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{
            "components/water_shader.zig",
            \\pub const WaterShader = struct {
            \\    pub const catalog_keys = .{ "mask" };
            \\    mask: []const u8 = "reservoir_mask_MISSING",
            \\};
        },
        // The prefab omits `mask`, so the default is what ships.
        .{ "prefabs/reservoir.jsonc", "{ \"WaterShader\": {} }\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", arena.allocator());
    const findings = try ck.check(arena.allocator(), game_dir, &test_resources, &.{});
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("components/water_shader.zig", findings[0].file);
    try testing.expectEqual(@as(usize, 3), findings[0].line);
    try testing.expectEqualStrings("mask", findings[0].site.component_field.field);
    try testing.expectEqualStrings("reservoir_mask_MISSING", findings[0].key);
}

test "check: pack scripts, component defaults and prefab/scene values are checked (#803)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        // A pack under the game dir (`@packs/...`): shown game-relative.
        .{ "packs/water-fx/components/water_shader.zig", fixture_component },
        .{ "packs/water-fx/scripts/playing/fx.zig", "const ok = .{ .catalog = \"sky__clouds\" };\nconst t = .{ .catalog = \"sky__cluods\" };\n" },
        // The pack's own prefab uses the bare local name.
        .{ "packs/water-fx/prefabs/pool.jsonc", "{ \"WaterShader\": { \"mask\": \"pool_MISSING\" } }\n" },
        // The game names the pack component by its namespaced key.
        .{ "scenes/main.jsonc", "{ \"entities\": [ { \"components\": { \"water_fx__WaterShader\": { \"mask\": \"scene_MISSING\" } } } ] }\n" },
        // A bare name in the GAME does not reach the pack component.
        .{ "prefabs/other.jsonc", "{ \"WaterShader\": { \"mask\": \"bare_in_game_ok\" } }\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", a);
    const pack_dir = try std.fs.path.join(a, &.{ game_dir, "packs", "water-fx" });
    const packs = [_]ck.Pack{.{ .name = "water-fx", .dir = pack_dir }};

    // Without the pack, nothing in it is seen.
    try testing.expectEqual(@as(usize, 0), (try ck.check(a, game_dir, &test_resources, &.{})).len);

    const findings = try ck.check(a, game_dir, &test_resources, &packs);
    try testing.expectEqual(@as(usize, 3), findings.len);

    try testing.expectEqualStrings("packs/water-fx/scripts/playing/fx.zig", findings[0].file);
    try testing.expectEqual(@as(usize, 2), findings[0].line);
    try testing.expectEqualStrings("sky__cluods", findings[0].key);
    try testing.expectEqualStrings("sky__clouds", findings[0].suggestion.?);

    try testing.expectEqualStrings("scenes/main.jsonc", findings[1].file);
    try testing.expectEqualStrings("water_fx__WaterShader", findings[1].site.component_field.component);
    try testing.expectEqualStrings("scene_MISSING", findings[1].key);

    try testing.expectEqualStrings("packs/water-fx/prefabs/pool.jsonc", findings[2].file);
    try testing.expectEqualStrings("WaterShader", findings[2].site.component_field.component);
    try testing.expectEqualStrings("pool_MISSING", findings[2].key);

    try testing.expectError(error.UnregisteredCatalogKey, ck.validate(testing.allocator, game_dir, &test_resources, &packs));
}

test "check: a pack outside the game dir; its registrations and misspelled opt-ins (#803)" {
    var game = testing.tmpDir(.{});
    defer game.cleanup();
    var pack = testing.tmpDir(.{});
    defer pack.cleanup();
    try writeTree(game.dir, &.{
        .{ "scripts/playing/fx.zig", "const t = .{ .catalog = \"pack_runtime\" };\n" },
    });
    try writeTree(pack.dir, &.{
        .{
            "components/water_shader.zig",
            \\pub const WaterShader = struct {
            \\    pub const catalog_keys = .{ "maks" };
            \\    mask: []const u8 = "reservoir_mask_MISSING",
            \\};
        },
        // A key the pack registers from code counts everywhere.
        .{ "scripts/playing/reg.zig", "try g.assets.register(\"pack_runtime\", .image, b);\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_dir = try game.dir.realPathFileAlloc(config.globalIo(), ".", a);
    const pack_dir = try pack.dir.realPathFileAlloc(config.globalIo(), ".", a);
    const packs = [_]ck.Pack{.{ .name = "fx", .dir = pack_dir }};

    const findings = try ck.check(a, game_dir, &test_resources, &packs);
    try testing.expectEqual(@as(usize, 1), findings.len);
    const shown = try std.fmt.allocPrint(a, "{s}/components/water_shader.zig", .{pack_dir});
    std.mem.replaceScalar(u8, shown, '\\', '/');
    try testing.expectEqualStrings(shown, findings[0].file);
    try testing.expectEqualStrings("fx__WaterShader", findings[0].site.unknown_field.component);
    try testing.expectEqualStrings("maks", findings[0].key);
}

test "scanZigKeys: escapes decoded, ++ literal chains joined, larger expressions left to runtime (#807)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\const a = .{ .catalog = "fog" ++ "_mask" };
        \\const b = .{ .catalog = "fog_ma\x78k", .x = 1 };
        \\const c = .{ .catalog = "fog" ++ suffix };
        \\const d = .{ .catalog = "fog_mask"[0..3] };
        \\const e = .{ .catalog = "bad\q" };
        \\try g.assets.register("run\x5ftime" ++ "_mask", .image, bytes);
        \\try g.assets.register("partial" ++ name, .image, bytes);
    ;
    const keys = try ck.scanZigKeys(arena.allocator(), src);
    try testing.expectEqual(@as(usize, 2), keys.catalog.len);
    try testing.expectEqualStrings("fog_mask", keys.catalog[0].key);
    try testing.expectEqual(@as(usize, 1), keys.catalog[0].line);
    try testing.expectEqualStrings("fog_maxk", keys.catalog[1].key);
    try testing.expectEqual(@as(usize, 2), keys.catalog[1].line);
    try testing.expectEqual(@as(usize, 1), keys.registered.len);
    try testing.expectEqualStrings("run_time_mask", keys.registered[0]);
}

test "parseKeyDecls: quoted field identifiers and escaped entries/defaults are decoded (#807)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const src =
        \\pub const Tex = struct {
        \\    pub const catalog_keys = .{ "type", "ma\x73k" };
        \\    @"type": []const u8 = "fog_ma\x73k",
        \\    mask: []const u8 = "reservoir_mask",
        \\};
    ;
    const decl = (try ck.parseKeyDecls(arena.allocator(), src, "Tex")).?;
    try testing.expectEqual(@as(usize, 0), decl.unknown.len);
    try testing.expectEqual(@as(usize, 2), decl.fields.len);
    try testing.expectEqualStrings("type", decl.fields[0]);
    try testing.expectEqualStrings("mask", decl.fields[1]);
    try testing.expectEqual(@as(usize, 2), decl.defaults.len);
    try testing.expectEqualStrings("type", decl.defaults[0].field);
    try testing.expectEqualStrings("fog_mask", decl.defaults[0].key);
}

test "check: .bridge.zig and symlinks are not scanned; sidecar skip only under scripts/flows/ (#807)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        .{ "components/.bridge.zig", "const t = .{ .catalog = \"bridge_MISSING\" };\n" },
        .{ "outside/linked.zig", "const t = .{ .catalog = \"linked_MISSING\" };\n" },
        // Not a flow sidecar: outside `scripts/flows/`, so checked.
        .{ "scripts/playing/fx.zig", "const t = .{ .catalog = \"fx_MISSING\" };\n" },
        .{ "scripts/playing/fx.flow.jsonc", "{}\n" },
    });
    const io = config.globalIo();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const target = try std.fs.path.join(a, &.{ game_dir, "outside", "linked.zig" });
    tmp.dir.symLink(io, target, "scripts/playing/linked.zig", .{}) catch return error.SkipZigTest;

    const findings = try ck.check(a, game_dir, &test_resources, &.{});
    try testing.expectEqual(@as(usize, 1), findings.len);
    try testing.expectEqualStrings("scripts/playing/fx.zig", findings[0].file);
    try testing.expectEqualStrings("fx_MISSING", findings[0].key);
}

test "check: a source over the read limit fails the check instead of passing (#807)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = config.globalIo();
    try tmp.dir.createDirPath(io, "scripts");
    const big = try testing.allocator.alloc(u8, 16 * 1024 * 1024 + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/huge.zig", .data = big });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const game_dir = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    try testing.expectError(error.SourceTooLarge, ck.check(arena.allocator(), game_dir, &test_resources, &.{}));
}

test "check: a pack component without opt-ins shadows the game's same-named one (#803)" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTree(tmp.dir, &.{
        // Only the GAME's WaterShader opts `mask` in.
        .{ "components/water_shader.zig", fixture_component },
        .{ "packs/water-fx/components/water_shader.zig", "pub const WaterShader = struct {\n    mask: []const u8 = \"\",\n};\n" },
        // The pack prefab's bare name is the pack's own component, whose
        // `mask` is a plain string.
        .{ "packs/water-fx/prefabs/pool.jsonc", "{ \"WaterShader\": { \"mask\": \"not_a_catalog_key\" } }\n" },
    });
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const game_dir = try tmp.dir.realPathFileAlloc(config.globalIo(), ".", a);
    const pack_dir = try std.fs.path.join(a, &.{ game_dir, "packs", "water-fx" });
    const packs = [_]ck.Pack{.{ .name = "water-fx", .dir = pack_dir }};

    try testing.expectEqual(@as(usize, 0), (try ck.check(a, game_dir, &test_resources, &packs)).len);
}
