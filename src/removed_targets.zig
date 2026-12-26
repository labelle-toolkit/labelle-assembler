//! Targets this assembler used to generate for and no longer does (the
//! `removed_backends.zig` pattern).
//!
//! The `ios` target was removed from labelle (labelle-assembler#951, Epic
//! #913): labelle-ios, its provider, is archived, and no backend declares an
//! ios platform any more. `ios` is no longer a `config.Platform` tag, so
//! `.platform = .ios` would otherwise fail the strict typed parse with a bare
//! "enum 'Platform' has no member named 'ios'", `--platform ios` with
//! "unknown platform", and an `.ios = .{ ... }` block with "unexpected
//! field". Those read like typos. This module names the target, says it was
//! removed, and says what to do instead, for every one of those doors:
//!
//!   * `project.labelle`: `.platform = .ios` and an `.ios` block (empty or
//!     not) fail with `error.TargetRemoved` (`check`).
//!   * the command line: `--platform ios` / `--target ios` (`lookup` +
//!     `message`), and `describe --target ios` reports the same reason.
//!   * a backend manifest that still declares an ios entry
//!     (`.platforms.ios`, `.frameworks.ios`, `.system_libs.ios`, or the
//!     `.ios` capability) fails with `error.BackendManifestDeclaresRemovedTarget`
//!     (`checkBackendManifest`).

const std = @import("std");

pub const Removed = struct {
    /// The former `config.Platform` tag / `--platform` / `--target` value.
    name: []const u8,
    /// Why, in a few words, for the hint.
    why: []const u8,
    /// The issue that removed it, for the hint (`labelle-assembler#NNN`).
    issue: []const u8,
};

pub const removed = [_]Removed{
    .{ .name = "ios", .why = "labelle-ios is archived", .issue = "labelle-assembler#951" },
};

/// What a user can build for instead.
pub const alternatives = "desktop, android or wasm";

pub const Error = error{ TargetRemoved, BackendManifestDeclaresRemovedTarget };

/// The removed-target row for `name`, if `name` names one.
pub fn lookup(name: []const u8) ?Removed {
    for (removed) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// The one-line reason a removed target cannot be used, e.g. "the 'ios'
/// target was removed from labelle (labelle-ios is archived;
/// labelle-assembler#951). Build for desktop, android or wasm."
pub fn writeReason(w: *std.Io.Writer, r: Removed) std.Io.Writer.Error!void {
    try w.print(
        "the '{s}' target was removed from labelle ({s}; {s}). Build for " ++ alternatives ++ ".",
        .{ r.name, r.why, r.issue },
    );
}

/// `writeReason` with the `labelle-assembler: ` prefix the command-line
/// errors and `describe` use, allocated in `arena`.
pub fn message(arena: std.mem.Allocator, r: Removed) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    errdefer aw.deinit();
    try aw.writer.writeAll("labelle-assembler: ");
    try writeReason(&aw.writer, r);
    return aw.toOwnedSlice();
}

/// Where a `project.labelle` names a removed target.
pub const Use = enum {
    /// `.platform = .<name>`.
    platform_key,
    /// A top-level `.<name> = ...` block (empty or not).
    block,
};

pub const Found = struct { target: Removed, use: Use };

/// The removed target the source names, if any (the first, in source
/// order): through its top-level `.platform` enum tag, or through a
/// top-level block keyed by the target's name. A source that does not
/// parse returns null: the strict typed parse owns that diagnostic.
pub fn findRemovedTarget(gpa: std.mem.Allocator, source: [:0]const u8) !?Found {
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
        const key = name.get(&zoir);
        if (std.mem.eql(u8, key, "platform")) {
            switch (root.vals.at(@intCast(i)).get(&zoir)) {
                .enum_literal => |tag| if (lookup(tag.get(&zoir))) |r| return .{ .target = r, .use = .platform_key },
                else => {}, // a type error: the typed parse's call
            }
        } else if (lookup(key)) |r| {
            // Any value, `.{}` included: the block configures a target
            // that no longer exists.
            return .{ .target = r, .use = .block };
        }
    }
    return null;
}

/// Write the user-facing hint for a removed target found in project.labelle.
pub fn writeHint(w: *std.Io.Writer, f: Found) std.Io.Writer.Error!void {
    switch (f.use) {
        .platform_key => try w.print("`.platform = .{s}`: ", .{f.target.name}),
        .block => try w.print("the `.{s}` block: ", .{f.target.name}),
    }
    try writeReason(w, f.target);
    switch (f.use) {
        .platform_key => try w.writeAll(" Set `.platform` to one of them, or remove the key."),
        .block => try w.print(" Delete the `.{s}` block.", .{f.target.name}),
    }
}

/// Fail with `error.TargetRemoved` (logging the hint) when the source names
/// a removed target.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const f = (try findRemovedTarget(gpa, source)) orelse return;
    const hint = try hintAlloc(gpa, f);
    defer gpa.free(hint);
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: {s}", .{hint});
    return error.TargetRemoved;
}

/// The full hint, allocated: no fixed buffer, so a longer hint is never cut
/// off (labelle-assembler#976, as #950 did for removed_backends). Caller owns the result.
fn hintAlloc(gpa: std.mem.Allocator, arg: Found) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    writeHint(&aw.writer, arg) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

/// Keys of the warnings already logged in this process (`firstTime`).
var warned: [32]u64 = undefined;
var warned_len: usize = 0;

/// True the first time `parts` is seen in this process, false after. For a
/// warning about a manifest that `generate` loads many times: log it once.
/// Past the table's size a warning simply repeats.
pub fn firstTime(parts: []const []const u8) bool {
    var h = std.hash.Wyhash.init(0);
    for (parts) |p| {
        h.update(p);
        h.update("\x00");
    }
    const key = h.final();
    for (warned[0..warned_len]) |k| if (k == key) return false;
    if (warned_len < warned.len) {
        warned[warned_len] = key;
        warned_len += 1;
    }
    return true;
}

// ── Backend manifests ─────────────────────────────────────────────────

/// A backend-manifest location that still names a removed target.
pub const ManifestUse = struct {
    target: Removed,
    /// The manifest key it sits under: `platforms`, `frameworks`,
    /// `system_libs` or `capabilities`.
    key: []const u8,
};

/// The per-target manifest tables a removed target could still sit in.
const manifest_tables = [_][]const u8{ "platforms", "frameworks", "system_libs" };

/// The first removed target a backend manifest still declares: a
/// `.platforms.<name>`, `.frameworks.<name>` or `.system_libs.<name>` entry,
/// or a `.<name>` capability. The manifest parse ignores unknown fields, so
/// without this pass such an entry would be dropped silently (or, for the
/// capability enum, fail as a bare parse error). A source that does not
/// parse returns null: the typed parse owns that diagnostic.
pub fn findInBackendManifest(gpa: std.mem.Allocator, source: [:0]const u8) !?ManifestUse {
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
        const key = name.get(&zoir);
        const val = root.vals.at(@intCast(i)).get(&zoir);
        if (std.mem.eql(u8, key, "capabilities")) {
            const list = switch (val) {
                .array_literal => |l| l,
                else => continue,
            };
            for (0..list.len) |j| switch (list.at(@intCast(j)).get(&zoir)) {
                .enum_literal => |tag| if (lookup(tag.get(&zoir))) |r| return .{ .target = r, .key = "capabilities" },
                else => {},
            };
            continue;
        }
        const table = for (manifest_tables) |t| {
            if (std.mem.eql(u8, key, t)) break t;
        } else continue;
        const fields = switch (val) {
            .struct_literal => |f| f,
            else => continue,
        };
        for (fields.names) |sub| {
            if (lookup(sub.get(&zoir))) |r| return .{ .target = r, .key = table };
        }
    }
    return null;
}

/// Write the hint for a backend manifest that still declares a removed target.
pub fn writeManifestHint(w: *std.Io.Writer, u: ManifestUse) std.Io.Writer.Error!void {
    if (std.mem.eql(u8, u.key, "capabilities")) {
        try w.print("declares the `.{s}` capability, but ", .{u.target.name});
    } else {
        try w.print("declares `.{s}.{s}`, but ", .{ u.key, u.target.name });
    }
    try writeReason(w, u.target);
    try w.print(" Remove the {s} entries from the backend manifest.", .{u.target.name});
}

/// Fail with `error.BackendManifestDeclaresRemovedTarget` (logging the hint,
/// prefixed with `label`, e.g. the manifest file name) when a backend
/// manifest still declares a removed target.
pub fn checkBackendManifest(gpa: std.mem.Allocator, source: [:0]const u8, label: []const u8) !void {
    const u = (try findInBackendManifest(gpa, source)) orelse return;
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    writeManifestHint(&aw.writer, u) catch return error.OutOfMemory;
    std.log.warn("labelle-assembler: {s} {s}", .{ label, aw.written() });
    return error.BackendManifestDeclaresRemovedTarget;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;
const config = @import("config.zig");

test "removed targets: none of them is still a config.Platform or config.Capability tag" {
    for (removed) |r| {
        try testing.expect(std.meta.stringToEnum(config.Platform, r.name) == null);
        try testing.expect(std.meta.stringToEnum(config.Capability, r.name) == null);
    }
}

test "removed targets: the reason names the target, why, the issue and the alternatives (#951)" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeReason(&w, lookup("ios").?);
    try testing.expectEqualStrings(
        "the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm.",
        w.buffered(),
    );
    const msg = try message(testing.allocator, lookup("ios").?);
    defer testing.allocator.free(msg);
    try testing.expect(std.mem.startsWith(u8, msg, "labelle-assembler: the 'ios' target was removed"));
    try testing.expect(lookup("android") == null);
    try testing.expect(lookup("desktop") == null);
}

test "removed targets: .platform = .ios is named (#951)" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .platform = .ios }",
        ".{\n    .name = \"g\",\n    // target\n    .platform = .ios,\n    .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" },\n}\n",
    };
    for (srcs) |src| {
        const f = (try findRemovedTarget(testing.allocator, src)) orelse return error.TestExpectedRemovedTarget;
        try testing.expectEqualStrings("ios", f.target.name);
        try testing.expectEqual(Use.platform_key, f.use);
        try testing.expectError(error.TargetRemoved, check(testing.allocator, src));
    }
}

test "removed targets: an .ios block, empty or not, is named and must be deleted (#951)" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .ios = .{} }",
        ".{ .name = \"g\", .ios = .{ .bundle_id = \"com.labelle.g\" } }",
        ".{ .name = \"g\", .ios = .{ .orientation = .landscape, .team_id = \"ABCDE12345\" } }",
        ".{ .name = \"g\", .ios = .{ .bundle_idd = \"typo\" } }",
    };
    for (srcs) |src| {
        const f = (try findRemovedTarget(testing.allocator, src)) orelse return error.TestExpectedRemovedTarget;
        try testing.expectEqual(Use.block, f.use);
        try testing.expectError(error.TargetRemoved, check(testing.allocator, src));
    }

    var buf: [384]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHint(&w, .{ .target = lookup("ios").?, .use = .block });
    try testing.expect(std.mem.startsWith(u8, w.buffered(), "the `.ios` block: the 'ios' target was removed from labelle"));
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "Delete the `.ios` block."));
}

test "removed targets: live targets, nested ios keys and malformed ZON pass" {
    const ok = [_][:0]const u8{
        ".{ .name = \"g\" }",
        ".{ .name = \"g\", .platform = .android }",
        ".{ .name = \"g\", .platform = .wasm, .android = .{} }",
        // `ios` below the top level is none of this pass's business: the
        // asset_compression key has its own warning (`target_keys`).
        ".{ .name = \"g\", .asset_compression = .{ .ios = .astc } }",
        ".{ .name = \"g\", .title = \"ios\" }",
        // A string is a type error the typed parse reports.
        ".{ .name = \"g\", .platform = \"ios\" }",
    };
    for (ok) |src| {
        try testing.expect((try findRemovedTarget(testing.allocator, src)) == null);
        try check(testing.allocator, src);
    }
    try testing.expect((try findRemovedTarget(testing.allocator, ".{ .platform = .ios")) == null);
}

test "removed targets: the parse every project.labelle site uses fails with TargetRemoved" {
    const plugin_params = @import("plugin_params.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .platform = .ios }",
        ".{ .name = \"g\", .ios = .{} }",
        ".{ .name = \"g\", .ios = .{ .app_name = \"G\" } }",
    };
    for (srcs) |src| {
        try testing.expectError(error.TargetRemoved, plugin_params.parseProjectConfig(arena.allocator(), src));
    }
}

test "removed targets: firstTime is true once per key" {
    try testing.expect(firstTime(&.{ "test", "a", "b" }));
    try testing.expect(!firstTime(&.{ "test", "a", "b" }));
    try testing.expect(firstTime(&.{ "test", "ab", "" }));
}

test "removed targets: a backend manifest that declares ios is named (#951)" {
    const cases = [_]struct { src: [:0]const u8, key: []const u8 }{
        .{ .src = ".{ .manifest_version = 2, .platforms = .{ .desktop = .{}, .ios = .{ .entry = \"t.txt\" } } }", .key = "platforms" },
        .{ .src = ".{ .manifest_version = 2, .frameworks = .{ .ios = .{ \"UIKit\" } } }", .key = "frameworks" },
        .{ .src = ".{ .manifest_version = 2, .system_libs = .{ .android = .{\"log\"}, .ios = .{} } }", .key = "system_libs" },
        .{ .src = ".{ .manifest_version = 2, .capabilities = .{ .screenshots, .ios } }", .key = "capabilities" },
    };
    for (cases) |c| {
        const u = (try findInBackendManifest(testing.allocator, c.src)) orelse return error.TestExpectedRemovedTarget;
        try testing.expectEqualStrings("ios", u.target.name);
        try testing.expectEqualStrings(c.key, u.key);
        try testing.expectError(error.BackendManifestDeclaresRemovedTarget, checkBackendManifest(testing.allocator, c.src, "backend.manifest.v2.zon"));
    }

    // The exact hint, per key.
    const hints = [_]struct { key: []const u8, want: []const u8 }{
        .{ .key = "platforms", .want = "declares `.platforms.ios`, but the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm. Remove the ios entries from the backend manifest." },
        .{ .key = "frameworks", .want = "declares `.frameworks.ios`, but the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm. Remove the ios entries from the backend manifest." },
        .{ .key = "system_libs", .want = "declares `.system_libs.ios`, but the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm. Remove the ios entries from the backend manifest." },
        .{ .key = "capabilities", .want = "declares the `.ios` capability, but the 'ios' target was removed from labelle (labelle-ios is archived; labelle-assembler#951). Build for desktop, android or wasm. Remove the ios entries from the backend manifest." },
    };
    for (hints) |hnt| {
        var buf: [384]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try writeManifestHint(&w, .{ .target = lookup("ios").?, .key = hnt.key });
        try testing.expectEqualStrings(hnt.want, w.buffered());
    }

    const ok = [_][:0]const u8{
        ".{ .manifest_version = 2, .platforms = .{ .desktop = .{} }, .frameworks = .{ .desktop = .{ .macos = .{\"IOSurface\"} } } }",
        ".{ .manifest_version = 2, .capabilities = .{ .android, .wasm } }",
        ".{ .manifest_version = 2, .platforms = }",
    };
    for (ok) |src| try checkBackendManifest(testing.allocator, src, "backend.manifest.v2.zon");
}

test "removed targets: a hint longer than the old 384-byte buffer is not cut off (#976)" {
    const long = Removed{ .name = &@as([200]u8, @splat('t')), .why = &@as([200]u8, @splat('w')), .issue = "labelle-assembler#976" };
    const hint = try hintAlloc(testing.allocator, .{ .target = long, .use = .block });
    defer testing.allocator.free(hint);
    try testing.expect(hint.len > 600);
    try testing.expect(std.mem.endsWith(u8, hint, "` block."));
    try testing.expect(std.mem.indexOf(u8, hint, long.why) != null);
}
