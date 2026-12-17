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

pub const Error = error{GamepadConfigRemoved};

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
