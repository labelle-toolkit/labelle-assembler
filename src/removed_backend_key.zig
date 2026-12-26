//! `project.labelle` without a `.backend_package`, and the `.backend` key
//! that used to stand in for it (labelle-assembler#1052, Epic #1050).
//!
//! `.backend = .<tag>` picked one of four backends the assembler knew, at a
//! version the assembler chose; no key at all meant bgfx. Both are gone: the
//! project names its backend package and version. The typed parse would say
//! "unexpected field 'backend'" or "missing required field", so this pre-pass
//! says what happened and prints the exact line to write. `upgrade backend`
//! makes the same edit (`rewrite`).

const std = @import("std");
const config = @import("config.zig");
const legacy_backends = @import("legacy_backends.zig");

pub const Error = error{ BackendKeyRemoved, BackendPackageMissing };

/// How a source that must change names its backend.
pub const Shape = union(enum) {
    /// `.backend` beside a `.backend_package`: the key is simply ignored
    /// history, delete it.
    redundant_key,
    /// `.backend = .<tag>` alone, for a backend that still exists.
    tag: legacy_backends.Backend,
    /// Neither key: it meant bgfx.
    missing,
    /// `.backend` alone with a value that was never a backend.
    unknown_key,
};

/// The shape of `source`, or null when it needs no change or does not parse
/// (the typed parse owns that diagnostic).
pub fn find(gpa: std.mem.Allocator, source: [:0]const u8) error{OutOfMemory}!?Shape {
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
    var has_package = false;
    var has_key = false;
    var tag: ?legacy_backends.Backend = null;
    for (root.names, 0..) |name, i| {
        const key = name.get(&zoir);
        // A `null` package was the optional's "not set".
        if (std.mem.eql(u8, key, "backend_package")) has_package = root.vals.at(@intCast(i)).get(&zoir) != .null;
        if (std.mem.eql(u8, key, "backend")) {
            has_key = true;
            switch (root.vals.at(@intCast(i)).get(&zoir)) {
                .enum_literal => |t| tag = std.meta.stringToEnum(legacy_backends.Backend, t.get(&zoir)),
                // A bare `null` was the optional's "not set", which meant
                // bgfx. (labelle-null is the enum literal `.null`.)
                .null => tag = .bgfx,
                else => {},
            }
        }
    }
    if (has_key and has_package) return .redundant_key;
    if (tag) |t| return .{ .tag = t };
    if (has_key) return .unknown_key;
    if (!has_package) return .missing;
    return null;
}

/// The `.backend_package` line that means what the source meant.
pub fn writePackageLine(w: *std.Io.Writer, bp: config.PluginDep) std.Io.Writer.Error!void {
    try w.print(".backend_package = .{{ .name = \"{s}\", .repo = \"{s}\", .version = \"{s}\" }},", .{ bp.name, bp.repo, bp.version });
}

/// The package a shape resolved to, or null when the source already has one
/// (or never named a backend that exists).
pub fn packageFor(shape: Shape) ?config.PluginDep {
    return switch (shape) {
        .redundant_key, .unknown_key => null,
        .tag => |t| legacy_backends.lastDefault(t),
        .missing => legacy_backends.lastDefault(.bgfx),
    };
}

pub fn writeHint(w: *std.Io.Writer, shape: Shape) std.Io.Writer.Error!void {
    switch (shape) {
        .redundant_key => try w.writeAll("the `.backend` key was removed (labelle-assembler#1052); `.backend_package` already names this project's backend, so delete the `.backend` line"),
        .tag, .missing => {
            if (shape == .tag)
                try w.writeAll("the `.backend` key was removed (labelle-assembler#1052): a project names its backend package and version. Replace the line with\n    ")
            else
                try w.writeAll("no `.backend_package`: a project names its backend package and version, there is no default (labelle-assembler#1052). It used to mean bgfx; add\n    ");
            try writePackageLine(w, packageFor(shape).?);
        },
        .unknown_key => try w.writeAll("the `.backend` key was removed (labelle-assembler#1052). Delete it and name the backend package and version in `.backend_package = .{ .name = \"...\", .repo = \"...\", .version = \"...\" }`"),
    }
    if (shape != .unknown_key) try w.writeAll("\nor run `labelle-assembler upgrade backend --project-root <project>`, which makes this edit");
}

/// Fail, logging the hint, when `source` needs the change. `removed_backends`
/// runs first: a backend that no longer exists gets its own message.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) (Error || error{OutOfMemory})!void {
    const shape = try find(gpa, source) orelse return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeHint(&aw.writer, shape) catch return error.OutOfMemory;
    std.log.warn("project.labelle: {s}", .{aw.written()});
    return if (shape == .missing) error.BackendPackageMissing else error.BackendKeyRemoved;
}

const testing = std.testing;

fn expectHint(source: [:0]const u8, want: []const []const u8) !void {
    const shape = (try find(testing.allocator, source)).?;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeHint(&aw.writer, shape);
    for (want) |part| testing.expect(std.mem.indexOf(u8, aw.written(), part) != null) catch |err| {
        std.debug.print("missing '{s}' in: {s}\n", .{ part, aw.written() });
        return err;
    };
}

test "a .backend tag prints the exact package line it stood for (#1052)" {
    try expectHint(".{ .name = \"g\", .backend = .bgfx }", &.{
        ".backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" },",
        "upgrade backend",
    });
    try expectHint(".{ .name = \"g\", .backend = .null }", &.{"labelle-null"});
    // Neither key, or a bare `null`, meant bgfx.
    try expectHint(".{ .name = \"g\", .backend = null }", &.{ "Replace the line", "labelle-bgfx" });
    try expectHint(".{ .name = \"g\", .backend = .bgfx, .backend_package = null }", &.{ "Replace the line", "labelle-bgfx" });
    try expectHint(".{ .name = \"g\", .backend_package = null }", &.{ "no `.backend_package`", "labelle-bgfx" });
    try expectHint(".{ .name = \"g\" }", &.{ "no `.backend_package`", "labelle-bgfx" });
}

test "a .backend key beside a .backend_package only has to go (#1052)" {
    try expectHint(".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"b\", .repo = \"local:../b\" } }", &.{"delete the `.backend` line"});
}

test "a project that names its package needs nothing; nested keys and broken files are not ours (#1052)" {
    for ([_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"b\", .repo = \"local:../b\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"b\", .repo = \"local:../b\" }, .gui = .{ .backend = .bgfx } }",
        ".{ .backend = .bgfx",
    }) |ok| try testing.expect((try find(testing.allocator, ok)) == null);
}

test "a value that was never a backend is not guessed at (#1052)" {
    try testing.expectEqual(Shape.unknown_key, (try find(testing.allocator, ".{ .name = \"g\", .backend = .bgxf }")).?);
    try testing.expectEqual(Shape.unknown_key, (try find(testing.allocator, ".{ .name = \"g\", .backend = \"bgfx\" }")).?);
}
