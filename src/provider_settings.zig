//! Shared project schema, mirrored by the CLI and assembler.
const std = @import("std");
const zon_owned = @import("zon_owned.zig");

pub const Entry = struct { package: []const u8, file: []const u8 };

pub fn validateProject(a: std.mem.Allocator, source: [:0]const u8) !void {
    const entries = try parse(a, source);
    defer zon_owned.free(a, entries);
    if (entries.len == 0) return;
    // Validate before parsing the full ProjectConfig, whose static defaults
    // cannot be safely released with zon.parse.free on a later rejection.
    const References = struct { plugins: []const struct { name: []const u8 } = &.{} };
    var diag: zon_owned.Diagnostics = .{};
    defer diag.deinit(a);
    const refs = try zon_owned.fromSliceAlloc(References, a, source, &diag, .{ .ignore_unknown_fields = true });
    defer zon_owned.free(a, refs);
    try validate(entries, refs.plugins);
}

pub fn validate(entries: []const Entry, plugins: anytype) !void {
    for (entries, 0..) |entry, i| {
        if (entry.package.len == 0) return error.InvalidProviderConfigPackage;
        if (entry.file.len == 0 or entry.file[0] == '/' or std.mem.indexOfAny(u8, entry.file, "\\:\x00") != null)
            return error.InvalidProviderConfigPath;
        var parts = std.mem.splitScalar(u8, entry.file, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, "..")) return error.InvalidProviderConfigPath;
        }
        for (entries[0..i]) |previous| if (std.mem.eql(u8, previous.package, entry.package)) return error.DuplicateProviderConfig;
        var declared = false;
        for (plugins) |plugin| if (std.mem.eql(u8, plugin.name, entry.package)) {
            declared = true;
        };
        if (!declared) return error.UndeclaredProviderConfig;
    }
}

/// Strictly parse this subtree even when a caller ignores other project fields.
/// Caller frees the returned entries with zon_owned.free.
pub fn parse(a: std.mem.Allocator, source: [:0]const u8) ![]const Entry {
    var ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    defer ast.deinit(a);
    if (ast.errors.len != 0) return error.ParseZon;
    var zoir = try std.zig.ZonGen.generate(a, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(a);
    if (zoir.hasCompileErrors()) return error.ParseZon;
    const fields = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return &.{}, // The owning project parser diagnoses the root.
    };
    for (fields.names, 0..) |name, i| {
        if (std.mem.eql(u8, name.get(&zoir), "provider_config")) {
            return zon_owned.fromZoirNodeAlloc([]const Entry, a, ast, zoir, fields.vals.at(@intCast(i)), null, .{});
        }
    }
    return &.{};
}

test "provider settings: strict mapping, declarations and portable paths" {
    const a = std.testing.allocator;
    const entries = try parse(a, ".{ .unrelated = true, .provider_config = .{ .{ .package = \"fixture\", .file = \"providers/settings.json\" } } }");
    defer zon_owned.free(a, entries);
    const plugins = [_]struct { name: []const u8 }{.{ .name = "fixture" }};
    try validate(entries, &plugins);
    try std.testing.expectError(error.ParseZon, parse(a, ".{ .provider_config = .{ .{ .package = \"fixture\", .file = \"x\", .typo = true } } }"));
    try std.testing.expectError(error.DuplicateProviderConfig, validate(&.{ entries[0], entries[0] }, &plugins));
    try std.testing.expectError(error.UndeclaredProviderConfig, validate(entries, plugins[0..0]));
    // The package rule is exact match against a declared plugin, nothing
    // narrower: a digit-leading name the scanner accepts (sanitize.zig) is
    // valid once declared, and only its absence from `.plugins` rejects it.
    const digit_led = [_]Entry{.{ .package = "3d_renderer", .file = "providers/renderer.json" }};
    try validate(&digit_led, &[_]struct { name: []const u8 }{.{ .name = "3d_renderer" }});
    try std.testing.expectError(error.UndeclaredProviderConfig, validate(&digit_led, &plugins));
    try std.testing.expectError(error.InvalidProviderConfigPackage, validate(&.{.{ .package = "", .file = "providers/x.json" }}, &plugins));
    for ([_][]const u8{ "", "../escape.json", "/absolute", "C:/absolute", "a\\b.json", "a//b.json" }) |path| {
        try std.testing.expectError(error.InvalidProviderConfigPath, validate(&.{.{ .package = "fixture", .file = path }}, &plugins));
    }
}
