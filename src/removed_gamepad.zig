//! Gamepad config this assembler used to offer and no longer does (the
//! `removed_backends.zig` / `removed_studio.zig` pattern).
//!
//! Gamepad support moved to the labelle-gamepad plugin (labelle-assembler#954,
//! Epic labelle-toolkit/labelle-gamepad#1, Phase D). The assembler no longer
//! stages a gamepad source, so `.gamepad` and `.gamepad_hidapi` in
//! `project.labelle` would otherwise fail the strict typed parse with a bare
//! "unexpected field". The owner decided a project that still sets them must
//! fail (Q6), so this pre-pass names the key and says what to declare instead.

const std = @import("std");

/// The removed `project.labelle` keys.
pub const keys = [_][]const u8{ "gamepad", "gamepad_hidapi" };

pub const Error = error{ GamepadConfigRemoved, BackendManifestPredatesGamepadPlugin };

/// Enum tags a backend manifest from before the labelle-gamepad plugin still
/// uses, and this assembler no longer knows: the `.gamepad_polling`
/// capability and the `gamepad_enabled` / `gamepad_hidapi` dep-option value
/// sources. A project pinning such a release (bgfx 0.55, wgpu 0.8.1, sdl
/// 0.7) would otherwise fail with a bare ZON parse error.
pub const legacy_manifest_tags = [_][]const u8{ "gamepad_polling", "gamepad_enabled", "gamepad_hidapi" };

/// The first gamepad-free release of each first-party backend.
pub const first_gamepad_free = [_]struct { backend: []const u8, version: []const u8 }{
    .{ .backend = "bgfx", .version = "0.56.0" },
    .{ .backend = "wgpu", .version = "0.9.0" },
    .{ .backend = "sdl", .version = "0.8.0" },
};

pub fn firstGamepadFree(backend: []const u8) ?[]const u8 {
    for (first_gamepad_free) |f| if (std.mem.eql(u8, f.backend, backend)) return f.version;
    return null;
}

/// The first legacy gamepad enum literal (`.gamepad_polling`, ...) used as a
/// VALUE anywhere in a backend manifest, or null. Token-based, so comments
/// and strings never match, and a field NAME (`.gamepad_enabled = ...`) does
/// not count: only an enum literal the typed parse would reject.
pub fn findInBackendManifest(source: [:0]const u8) ?[]const u8 {
    var tok: std.zig.Tokenizer = .init(source);
    var prev: std.zig.Token.Tag = .invalid;
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) return null;
        defer prev = t.tag;
        if (prev != .period or t.tag != .identifier) continue;
        const name = source[t.loc.start..t.loc.end];
        const tag = for (legacy_manifest_tags) |k| {
            if (std.mem.eql(u8, name, k)) break k;
        } else continue;
        var peek = tok;
        if (peek.next().tag == .equal) continue; // a field name, not a value
        return tag;
    }
}

/// Fail with `error.BackendManifestPredatesGamepadPlugin` (logging the tag,
/// prefixed with `label`, e.g. the manifest file name) when a backend
/// manifest predates the labelle-gamepad plugin.
pub fn checkBackendManifest(source: [:0]const u8, label: []const u8) Error!void {
    const tag = findInBackendManifest(source) orelse return;
    std.log.warn("labelle-assembler: {s} still uses `.{s}`; that backend release predates the labelle-gamepad plugin (labelle-assembler#954)", .{ label, tag });
    return error.BackendManifestPredatesGamepadPlugin;
}

/// The project-level diagnostic for `error.BackendManifestPredatesGamepadPlugin`.
pub fn writeManifestMessage(w: *std.Io.Writer, backend: []const u8, file: []const u8, pkg_dir: []const u8) std.Io.Writer.Error!void {
    try w.print("labelle-assembler: backend '{s}': {s} at '{s}' predates labelle-gamepad: it still declares gamepad support " ++
        "(`.gamepad_polling`, `gamepad_enabled`/`gamepad_hidapi` dep options) this assembler removed (labelle-assembler#954). ", .{ backend, file, pkg_dir });
    if (firstGamepadFree(backend)) |v| {
        try w.print("Pin labelle-{s} >= {s} (`labelle-assembler upgrade backend`), and declare the labelle-gamepad plugin for gamepads.", .{ backend, v });
    } else {
        try w.writeAll("Use a release of the backend without them (labelle-bgfx >= 0.56.0, labelle-wgpu >= 0.9.0, labelle-sdl >= 0.8.0), " ++
            "or remove them from its manifest, and declare the labelle-gamepad plugin for gamepads.");
    }
}

/// The hint printed after naming the key.
pub const hint = "gamepad support moved to the labelle-gamepad plugin (labelle-assembler#954); " ++
    "remove the key and declare the labelle-gamepad plugin in `.plugins` " ++
    "(`.{ .name = \"gamepad\", .repo = \"github.com/labelle-toolkit/labelle-gamepad\", .version = \"...\" }`)";

/// The first removed key the source's top level still sets, if any. A source
/// that does not parse returns null: the strict typed parse owns that
/// diagnostic.
pub fn findRemovedKey(gpa: std.mem.Allocator, source: [:0]const u8) !?[]const u8 {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return null;
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{});
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return null;

    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return null,
    };
    for (root.names) |name| {
        const key = name.get(&zoir);
        for (keys) |k| {
            if (std.mem.eql(u8, key, k)) return k;
        }
    }
    return null;
}

/// Fail with `error.GamepadConfigRemoved` (logging the hint) when
/// `project.labelle` still sets `.gamepad` or `.gamepad_hidapi`.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const key = (try findRemovedKey(gpa, source)) orelse return;
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: `.{s}`: {s}", .{ key, hint });
    return error.GamepadConfigRemoved;
}

const testing = std.testing;

test "check: .gamepad and .gamepad_hidapi fail with GamepadConfigRemoved, whatever their value" {
    const srcs = [_][:0]const u8{
        \\.{ .name = "game", .gamepad = .auto }
        ,
        \\.{ .name = "game", .gamepad = .none }
        ,
        \\.{ .name = "game", .gamepad_hidapi = true }
        ,
        \\.{ .name = "game", .gamepad_hidapi = false }
        ,
        \\.{
        \\    .name = "game",
        \\    // input
        \\    .backend = .bgfx,
        \\    .gamepad = .none,
        \\}
        ,
    };
    for (srcs) |src| try testing.expectError(error.GamepadConfigRemoved, check(testing.allocator, src));
    try testing.expectEqualStrings("gamepad_hidapi", (try findRemovedKey(testing.allocator, ".{ .name = \"g\", .gamepad_hidapi = true }")).?);
}

test "check: the plugin declaration, nested keys and malformed ZON pass" {
    const ok = [_][:0]const u8{
        ".{ .name = \"game\" }",
        // The replacement itself.
        ".{ .name = \"game\", .plugins = .{ .{ .name = \"gamepad\", .repo = \"github.com/labelle-toolkit/labelle-gamepad\", .version = \"0.3.0\" } } }",
        // A plugin param of the same name is not the removed top-level key.
        ".{ .name = \"game\", .plugins = .{ .{ .name = \"gamepad\", .repo = \"local:../g\", .params = .{ .gamepad = 1 } } } }",
        // Malformed ZON is the typed parse's call.
        ".{ .name = ",
    };
    for (ok) |src| try check(testing.allocator, src);
}

test "hint: names the plugin, its repo, the ticket and what to do" {
    try testing.expect(std.mem.indexOf(u8, hint, "labelle-gamepad plugin") != null);
    try testing.expect(std.mem.indexOf(u8, hint, "github.com/labelle-toolkit/labelle-gamepad") != null);
    try testing.expect(std.mem.indexOf(u8, hint, "labelle-assembler#954") != null);
    try testing.expect(std.mem.indexOf(u8, hint, "remove the key") != null);
}

test "findInBackendManifest: legacy gamepad tags as values, not comments or field names" {
    try testing.expectEqualStrings("gamepad_polling", findInBackendManifest(".{ .capabilities = .{ .compressed_textures, .gamepad_polling } }").?);
    try testing.expectEqualStrings("gamepad_enabled", findInBackendManifest(".{ .dep_options = .{ .{ .name = \"gamepad_enabled\", .value = .gamepad_enabled } } }").?);
    try testing.expectEqual(@as(?[]const u8, null), findInBackendManifest(
        \\.{
        \\    // NOT declared: `.gamepad_polling`, gamepads come from labelle-gamepad.
        \\    .capabilities = .{},
        \\    .gamepad_hidapi = true,
        \\}
    ));
    try testing.expectError(error.BackendManifestPredatesGamepadPlugin, checkBackendManifest(".{ .capabilities = .{ .gamepad_polling } }", "x"));
    try checkBackendManifest(".{ .capabilities = .{ .screenshots } }", "x");
}

test "the predates-labelle-gamepad message names the first gamepad-free release" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeManifestMessage(&w, "wgpu", "backend.manifest.v2.zon", "/pkgs/wgpu/0.8.1");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "backend 'wgpu'") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "Pin labelle-wgpu >= 0.9.0") != null);
    // The defaults this assembler pins are at least the gamepad-free ones.
    const config = @import("config.zig");
    for (first_gamepad_free) |f| {
        const bp = config.ProjectConfig.builtinProvider(std.meta.stringToEnum(config.Backend, f.backend).?).?;
        try testing.expect(try config.pinAtLeast(bp.version, f.version));
    }
}
