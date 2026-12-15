//! Backends this assembler used to offer and no longer does (the
//! `ios_moved_keys.zig` pattern).
//!
//! sokol was removed from labelle (labelle-assembler#914, Epic #913): it is
//! no longer a `config.Backend` tag, so `.backend = .sokol` would otherwise
//! fail the strict typed parse with a bare "enum 'Backend' has no member named
//! 'sokol'" that reads like a typo. This pre-pass names the backend, says it
//! was removed, and points at the replacement instead. The same hint serves
//! `--backend sokol` on the command line (`generate` and `init`).

const std = @import("std");

pub const Removed = struct {
    /// The former `.backend` enum tag / `--backend` value.
    name: []const u8,
    /// What to use instead.
    replacement: []const u8,
};

pub const removed = [_]Removed{
    .{ .name = "sokol", .replacement = "bgfx" },
};

pub const Error = error{BackendRemoved};

/// The removed-backend row for `name`, if `name` names one.
pub fn lookup(name: []const u8) ?Removed {
    for (removed) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// The removed backend the source's top-level `.backend` names, if any.
/// A source that does not parse returns null: the strict typed parse owns
/// that diagnostic.
pub fn findRemovedBackend(gpa: std.mem.Allocator, source: [:0]const u8) !?Removed {
    var ast = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len != 0) return null;
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return null;

    const root = switch (std.zig.Zoir.Node.Index.root.get(&zoir)) {
        .struct_literal => |fields| fields,
        else => return null,
    };
    for (root.names, 0..) |name, i| {
        if (!std.mem.eql(u8, name.get(&zoir), "backend")) continue;
        return switch (root.vals.at(@intCast(i)).get(&zoir)) {
            .enum_literal => |tag| lookup(tag.get(&zoir)),
            else => null, // a type error: the typed parse's call
        };
    }
    return null;
}

/// Write the user-facing hint for a removed backend.
pub fn writeHint(w: *std.Io.Writer, r: Removed) std.Io.Writer.Error!void {
    try w.print(
        "the {s} backend was removed from labelle (labelle-assembler#914); " ++
            "switch to another backend, e.g. `.backend = .{s}`",
        .{ r.name, r.replacement },
    );
}

/// Fail with `error.BackendRemoved` (logging the hint) when the source's
/// `.backend` names a removed backend.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const r = (try findRemovedBackend(gpa, source)) orelse return;
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    writeHint(&w, r) catch {};
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: {s}", .{w.buffered()});
    return error.BackendRemoved;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const config = @import("config.zig");

test "removed backends: none of them is still a config.Backend tag" {
    for (removed) |r| {
        try testing.expect(std.meta.stringToEnum(config.Backend, r.name) == null);
        // The replacement must be a real backend.
        try testing.expect(std.meta.stringToEnum(config.Backend, r.replacement) != null);
    }
}

test "removed backends: .backend = .sokol is named, with the replacement" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend = .sokol }",
        ".{\n    .name = \"g\",\n    // renderer\n    .backend = .sokol,\n    .title = \"T\",\n}\n",
    };
    for (srcs) |src| {
        const r = (try findRemovedBackend(testing.allocator, src)) orelse return error.TestExpectedRemovedBackend;
        try testing.expectEqualStrings("sokol", r.name);
        try testing.expectError(error.BackendRemoved, check(testing.allocator, src));
    }

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHint(&w, lookup("sokol").?);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "the sokol backend was removed from labelle") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "`.backend = .bgfx`") != null);
}

test "removed backends: a live backend, a missing key and malformed ZON pass" {
    const ok = [_][:0]const u8{
        ".{ .name = \"g\" }",
        ".{ .name = \"g\", .backend = .bgfx }",
        // `sokol` outside the top-level `.backend` is none of this pass's business.
        ".{ .name = \"g\", .title = \"sokol\", .gui = .{ .backend = .sokol } }",
        // A string is a type error the typed parse reports.
        ".{ .name = \"g\", .backend = \"sokol\" }",
    };
    for (ok) |src| {
        try testing.expect((try findRemovedBackend(testing.allocator, src)) == null);
        try check(testing.allocator, src);
    }
    try testing.expect((try findRemovedBackend(testing.allocator, ".{ .backend = .sokol")) == null);
}

test "removed backends: the parse every project.labelle site uses fails with BackendRemoved" {
    const plugin_params = @import("plugin_params.zig");
    try testing.expectError(
        error.BackendRemoved,
        plugin_params.parseProjectConfig(testing.allocator, ".{ .name = \"g\", .backend = .sokol }"),
    );
}
