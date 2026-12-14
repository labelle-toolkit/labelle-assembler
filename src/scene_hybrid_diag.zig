//! HybridForm child-entry diagnostic (labelle-assembler#649): finds the
//! flat keys that clash with an `overrides:` / `components:` wrapper,
//! tracks where an entry sits in the scene file, and renders a message
//! that names the entry, the keys, and both valid shapes. Split out of
//! `scene_manifest.zig` (which re-exports every public name here) to keep
//! that file under the 1000-line limit.

const std = @import("std");
const isFlatComponentKey = @import("scene_keys.zig").isFlatComponentKey;

/// What `findHybridConflict` reports about a hybrid-form entity: the
/// wrapper key (`"overrides"` / `"components"`, same precedence as
/// `checkHybridForm`), the first flat content key in source order, and
/// how many flat content keys the entity carries in total. Slices
/// borrow from the parsed JSON object.
pub const HybridConflict = struct {
    wrapper: []const u8,
    first_key: []const u8,
    key_count: usize,
};

/// `checkHybridForm` plus the offending flat keys, so diagnostics can
/// name the conflict (`Position`) instead of only the rule (#649).
///
/// pub: re-exported by `scene_manifest.zig`.
pub fn findHybridConflict(obj: std.json.ObjectMap) ?HybridConflict {
    var first_key: ?[]const u8 = null;
    var key_count: usize = 0;
    var has_overrides = false;
    var has_components = false;
    var iter = obj.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        if (isFlatComponentKey(key)) {
            if (first_key == null) first_key = key;
            key_count += 1;
        } else if (std.mem.eql(u8, key, "overrides")) {
            has_overrides = true;
        } else if (std.mem.eql(u8, key, "components")) {
            has_components = true;
        }
    }
    const key = first_key orelse return null;
    const wrapper: []const u8 = if (has_overrides)
        "overrides"
    else if (has_components)
        "components"
    else
        return null;
    return .{ .wrapper = wrapper, .first_key = key, .key_count = key_count };
}

/// Where an entity sits in a scene file, as a parent-linked chain of
/// stack nodes built while `validateChildrenArrayDepth` recurses (no
/// allocation). Renders as e.g. `children[3].children[0]`,
/// `root.children[1]`, `entities[2]`, or `[4].children[0]` for a
/// child of bundle entry 4.
pub const EntityPath = struct {
    parent: ?*const EntityPath = null,
    /// JSON key of this segment; empty for a bare array index (bundle
    /// entries, whose array is the file itself).
    key: []const u8,
    index: ?usize = null,

    pub fn format(self: EntityPath, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.parent) |p| {
            try p.format(w);
            if (self.key.len > 0) try w.writeByte('.');
        }
        try w.writeAll(self.key);
        if (self.index) |i| try w.print("[{d}]", .{i});
    }
};

/// Render the child-entry HybridForm diagnostic (#649): which entry
/// (path plus its `prefab`, when it has one), which flat keys clash
/// with which wrapper, and the two valid shapes spelled out with the
/// entry's own prefab and key. Split from the call site so the text is
/// unit-testable without capturing stderr.
///
/// pub: re-exported by `scene_manifest.zig`.
pub fn writeChildHybridDiagnostic(
    w: *std.Io.Writer,
    display_path: []const u8,
    path: EntityPath,
    obj: std.json.ObjectMap,
    conflict: HybridConflict,
) std.Io.Writer.Error!void {
    const prefab: ?[]const u8 = if (obj.get("prefab")) |v| switch (v) {
        .string => |s| s,
        else => null,
    } else null;

    try w.print("labelle-assembler: scene '{s}', child entry {f}", .{ display_path, path });
    if (prefab) |p| try w.print(" (prefab '{s}')", .{p});
    try w.print(":\n  flat component keys [{s}", .{conflict.first_key});
    if (conflict.key_count > 1) try w.print(" and {d} more", .{conflict.key_count - 1});
    try w.print(
        "] conflict with the '{s}:' wrapper on the same entry (RFC #596 axis 2).\n" ++
            "  Pick one shape:\n",
        .{conflict.wrapper},
    );

    // Both valid shapes, led by the entry's own prefab when it has one.
    // A prefab reference wraps in `overrides`: `components` there is a
    // warned legacy synonym (RFC #560), so don't suggest it.
    const wrap_key = if (prefab != null) "overrides" else conflict.wrapper;
    try writeShapeLead(w, prefab);
    try w.print("\"{s}\": {{ \"{s}\": ..., ... }} }}   // wrapped\n", .{ wrap_key, conflict.first_key });
    try writeShapeLead(w, prefab);
    try w.print("\"{s}\": ..., ... }}   // flat\n", .{conflict.first_key});
}

fn writeShapeLead(w: *std.Io.Writer, prefab: ?[]const u8) std.Io.Writer.Error!void {
    try w.writeAll("    { ");
    if (prefab) |p| try w.print("\"prefab\": \"{s}\", ", .{p});
}

// ── Tests ──────────────────────────────────────────────────────────────

const testing = std.testing;

fn render(src: []const u8, path: EntityPath, out: []u8) ![]const u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, src, .{});
    defer parsed.deinit();
    const obj = parsed.value.object;
    const conflict = findHybridConflict(obj) orelse return error.TestExpectedConflict;
    var w: std.Io.Writer = .fixed(out);
    try writeChildHybridDiagnostic(&w, "scenes/qa.jsonc", path, obj, conflict);
    return w.buffered();
}

test "findHybridConflict: names the first flat key and counts the rest" {
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{ "prefab": "x", "Position": {}, "overrides": {}, "Speed": {}, "@slot": {} }
    , .{});
    defer parsed.deinit();
    const c = findHybridConflict(parsed.value.object).?;
    try testing.expectEqualStrings("overrides", c.wrapper);
    try testing.expectEqualStrings("Position", c.first_key);
    try testing.expectEqual(@as(usize, 3), c.key_count);
}

test "findHybridConflict: no wrapper or no flat key is not a conflict" {
    var flat = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{ "prefab": "x", "Position": {} }
    , .{});
    defer flat.deinit();
    try testing.expect(findHybridConflict(flat.value.object) == null);
    var wrapped = try std.json.parseFromSlice(std.json.Value, testing.allocator,
        \\{ "prefab": "x", "overrides": { "Position": {} } }
    , .{});
    defer wrapped.deinit();
    try testing.expect(findHybridConflict(wrapped.value.object) == null);
}

test "EntityPath: renders nested, root, entities, and bundle paths" {
    var buf: [128]u8 = undefined;
    const top: EntityPath = .{ .key = "children", .index = 3 };
    const nested: EntityPath = .{ .parent = &top, .key = "children", .index = 0 };
    try testing.expectEqualStrings("children[3].children[0]", try std.fmt.bufPrint(&buf, "{f}", .{nested}));

    const root: EntityPath = .{ .key = "root" };
    const under_root: EntityPath = .{ .parent = &root, .key = "children", .index = 1 };
    try testing.expectEqualStrings("root.children[1]", try std.fmt.bufPrint(&buf, "{f}", .{under_root}));

    const entities: EntityPath = .{ .key = "entities", .index = 2 };
    try testing.expectEqualStrings("entities[2]", try std.fmt.bufPrint(&buf, "{f}", .{entities}));

    const bundle: EntityPath = .{ .key = "", .index = 4 };
    const bundle_child: EntityPath = .{ .parent = &bundle, .key = "children", .index = 0 };
    try testing.expectEqualStrings("[4].children[0]", try std.fmt.bufPrint(&buf, "{f}", .{bundle_child}));
}

test "writeChildHybridDiagnostic: overrides entry names path, prefab, key, and both shapes" {
    var out: [1024]u8 = undefined;
    const got = try render(
        \\{ "prefab": "hydroponics", "Position": { "x": 1 }, "overrides": { "Storage": {} } }
    , .{ .key = "children", .index = 3 }, &out);
    try testing.expectEqualStrings(
        "labelle-assembler: scene 'scenes/qa.jsonc', child entry children[3] (prefab 'hydroponics'):\n" ++
            "  flat component keys [Position] conflict with the 'overrides:' wrapper on the same entry (RFC #596 axis 2).\n" ++
            "  Pick one shape:\n" ++
            "    { \"prefab\": \"hydroponics\", \"overrides\": { \"Position\": ..., ... } }   // wrapped\n" ++
            "    { \"prefab\": \"hydroponics\", \"Position\": ..., ... }   // flat\n",
        got,
    );
}

test "writeChildHybridDiagnostic: components on a prefab ref suggests overrides, not the legacy synonym" {
    var out: [1024]u8 = undefined;
    const got = try render(
        \\{ "prefab": "enemy", "Sprite": {}, "components": { "Health": {} } }
    , .{ .key = "children", .index = 0 }, &out);
    try testing.expectEqualStrings(
        "labelle-assembler: scene 'scenes/qa.jsonc', child entry children[0] (prefab 'enemy'):\n" ++
            "  flat component keys [Sprite] conflict with the 'components:' wrapper on the same entry (RFC #596 axis 2).\n" ++
            "  Pick one shape:\n" ++
            "    { \"prefab\": \"enemy\", \"overrides\": { \"Sprite\": ..., ... } }   // wrapped\n" ++
            "    { \"prefab\": \"enemy\", \"Sprite\": ..., ... }   // flat\n",
        got,
    );
}

test "writeChildHybridDiagnostic: components entry without prefab, several keys" {
    var out: [1024]u8 = undefined;
    const parent: EntityPath = .{ .key = "children", .index = 1 };
    const got = try render(
        \\{ "components": { "Image": {} }, "Sprite": {}, "Position": {}, "children": [] }
    , .{ .parent = &parent, .key = "children", .index = 0 }, &out);
    try testing.expectEqualStrings(
        "labelle-assembler: scene 'scenes/qa.jsonc', child entry children[1].children[0]:\n" ++
            "  flat component keys [Sprite and 1 more] conflict with the 'components:' wrapper on the same entry (RFC #596 axis 2).\n" ++
            "  Pick one shape:\n" ++
            "    { \"components\": { \"Sprite\": ..., ... } }   // wrapped\n" ++
            "    { \"Sprite\": ..., ... }   // flat\n",
        got,
    );
}
