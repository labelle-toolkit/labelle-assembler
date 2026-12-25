//! Backends this assembler used to offer and no longer does (the
//! `android_moved_keys.zig` pattern).
//!
//! sokol (labelle-assembler#914) and raylib (labelle-assembler#941) were
//! removed from labelle (Epic #913): neither is a `legacy_backends.Backend` tag any
//! more, so `.backend = .sokol` would otherwise fail the strict typed parse
//! with a bare "enum 'Backend' has no member named 'sokol'" that reads like a
//! typo. This pre-pass names the backend, says it was removed, and points at
//! the replacement instead. The same hint serves `--backend sokol` on the
//! command line (`generate` and `init`).

const std = @import("std");
const config = @import("config.zig");
const legacy_backends = @import("legacy_backends.zig");

pub const Removed = struct {
    /// The former `.backend` enum tag / `--backend` value.
    name: []const u8,
    /// What to use instead.
    replacement: []const u8,
    /// The issue that removed it, for the hint (`labelle-assembler#NNN`).
    issue: []const u8,
};

pub const removed = [_]Removed{
    .{ .name = "sokol", .replacement = "bgfx", .issue = "labelle-assembler#914" },
    .{ .name = "raylib", .replacement = "bgfx", .issue = "labelle-assembler#941" },
};

pub const Error = error{BackendRemoved};

/// The removed-backend row for `name`, if `name` names one.
pub fn lookup(name: []const u8) ?Removed {
    for (removed) |r| {
        if (std.mem.eql(u8, r.name, name)) return r;
    }
    return null;
}

/// The removed backend the source names, if any: through its top-level
/// `.backend` enum tag, or through a `.backend_package` whose `.repo` is the
/// removed backend's OFFICIAL package (`github.com/labelle-toolkit/labelle-sokol`,
/// `.../labelle-raylib`). A fork or a `local:` checkout is a third-party
/// backend and passes (#990). A source that does not parse returns null: the
/// strict typed parse owns that diagnostic.
pub fn findRemovedBackend(gpa: std.mem.Allocator, source: [:0]const u8) !?Removed {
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
    for (root.names, 0..) |name, i| {
        const key = name.get(&zoir);
        const val = root.vals.at(@intCast(i)).get(&zoir);
        if (std.mem.eql(u8, key, "backend")) {
            switch (val) {
                .enum_literal => |tag| if (lookup(tag.get(&zoir))) |r| return r,
                else => {}, // a type error: the typed parse's call
            }
        } else if (std.mem.eql(u8, key, "backend_package")) {
            if (lookupPackage(&zoir, val)) |r| return r;
        }
    }
    return null;
}

/// The removed backend a `.backend_package = .{ .repo = "..." }` literal points
/// at: the repo is the official `labelle-<name>` for a removed `<name>`.
fn lookupPackage(zoir: *const std.zig.Zoir, val: std.zig.Zoir.Node) ?Removed {
    const fields = switch (val) {
        .struct_literal => |f| f,
        else => return null,
    };
    for (fields.names, 0..) |name, i| {
        if (!std.mem.eql(u8, name.get(zoir), "repo")) continue;
        const repo = switch (fields.vals.at(@intCast(i)).get(zoir)) {
            .string_literal => |str| str,
            else => return null,
        };
        return lookupRepo(repo);
    }
    return null;
}

/// Where the removed backends' official packages lived.
const official_prefix = "github.com/labelle-toolkit/labelle-";

/// The removed backend a `.repo` string names: it is the official
/// `github.com/labelle-toolkit/labelle-<name>` for a removed `<name>`. The repo
/// is first normalised the way `config.sameRemote` does (#949): a `git+`
/// prefix, a scheme, a `?ref=`/`#sha` suffix, trailing slashes and a `.git`
/// suffix are dropped, so every spelling the fetcher accepts for the official
/// package is caught. It is matched case-insensitively: GitHub resolves
/// `Labelle-Toolkit/Labelle-Raylib` to the same repository.
///
/// Only the official repository (#990): the error explains why that package
/// disappeared. A fork (`github.com/<anyone>/labelle-raylib`) or a `local:`
/// checkout is the user's explicit choice to keep the backend alive out of
/// tree, so it passes as a third-party backend and, like any other, must
/// ship its own manifest (`requireManifestIfExternal`).
fn lookupRepo(repo: []const u8) ?Removed {
    var r = config.normalizeRemote(repo);
    if (std.mem.startsWith(u8, r, "local:")) return null;
    if (std.ascii.endsWithIgnoreCase(r, ".git")) r = r[0 .. r.len - ".git".len];
    if (!std.ascii.startsWithIgnoreCase(r, official_prefix)) return null;
    const name = r[official_prefix.len..];
    for (removed) |row| {
        if (std.ascii.eqlIgnoreCase(row.name, name)) return row;
    }
    return null;
}

/// Write the user-facing hint for a removed backend.
pub fn writeHint(w: *std.Io.Writer, r: Removed) std.Io.Writer.Error!void {
    try w.print(
        "the {s} backend was removed from labelle ({s}); " ++
            "switch to another backend, e.g. labelle-{s}, in `.backend_package`",
        .{ r.name, r.issue, r.replacement },
    );
}

/// Fail with `error.BackendRemoved` (logging the hint) when the source's
/// `.backend` names a removed backend.
pub fn check(gpa: std.mem.Allocator, source: [:0]const u8) !void {
    const r = (try findRemovedBackend(gpa, source)) orelse return;
    const hint = try hintAlloc(gpa, r);
    defer gpa.free(hint);
    // `warn`, not `err`: like the typed parse's diagnostic, this is the
    // DETAIL of a failure the command layer reports as an error.
    std.log.warn("project.labelle: {s}", .{hint});
    return error.BackendRemoved;
}

/// The full hint for `r`, allocated: no fixed buffer, so a longer hint (a
/// longer replacement or issue reference) is never cut off (#950). Caller
/// owns the result.
fn hintAlloc(gpa: std.mem.Allocator, r: Removed) error{OutOfMemory}![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    writeHint(&aw.writer, r) catch return error.OutOfMemory;
    return aw.toOwnedSlice();
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

test "removed backends: none of them is still a legacy_backends.Backend tag" {
    for (removed) |r| {
        try testing.expect(std.meta.stringToEnum(legacy_backends.Backend, r.name) == null);
        // The replacement must be a real backend.
        try testing.expect(std.meta.stringToEnum(legacy_backends.Backend, r.replacement) != null);
    }
}

test "removed backends: .backend = .raylib is named, with the replacement and its issue (#941)" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend = .raylib }",
        ".{\n    .name = \"g\",\n    .backend = .raylib,\n    .title = \"T\",\n}\n",
    };
    for (srcs) |src| {
        const r = (try findRemovedBackend(testing.allocator, src)) orelse return error.TestExpectedRemovedBackend;
        try testing.expectEqualStrings("raylib", r.name);
        try testing.expectError(error.BackendRemoved, check(testing.allocator, src));
    }

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeHint(&w, lookup("raylib").?);
    try testing.expectEqualStrings(
        "the raylib backend was removed from labelle (labelle-assembler#941); switch to another backend, e.g. labelle-bgfx, in `.backend_package`",
        w.buffered(),
    );
}

test "removed backends: a .backend_package pointing at the official labelle-raylib is named too (#941)" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"github.com/labelle-toolkit/labelle-raylib\", .version = \"0.4.2\" } }",
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"r\", .repo = \"https://github.com/labelle-toolkit/labelle-raylib\" } }",
    };
    for (srcs) |src| {
        const r = (try findRemovedBackend(testing.allocator, src)) orelse return error.TestExpectedRemovedBackend;
        try testing.expectEqualStrings("raylib", r.name);
        try testing.expectError(error.BackendRemoved, check(testing.allocator, src));
    }
    // A third-party package merely NAMED raylib, a fork or a `local:`
    // checkout of labelle-raylib (#990), or `raylib` outside the top-level
    // `.backend`, passes.
    const ok = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"github.com/acme/acme-raylib\", .version = \"1.0.0\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"github.com/acme/labelle-raylib\", .version = \"0.4.2\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib_v2\", .repo = \"local:../labelle-raylib/\" } }",
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"r\", .repo = \"local:../labelle-raylib\" } }",
        ".{ .name = \"g\", .title = \"raylib\", .gui = .{ .backend = .raylib } }",
    };
    for (ok) |src| try testing.expect((try findRemovedBackend(testing.allocator, src)) == null);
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
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "the sokol backend was removed from labelle (labelle-assembler#914)") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "labelle-bgfx, in `.backend_package`") != null);
}

test "removed backends: a .backend_package pointing at the official labelle-sokol is named too" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"sokol\", .repo = \"github.com/labelle-toolkit/labelle-sokol\", .version = \"0.6.1\" } }",
    };
    for (srcs) |src| {
        const r = (try findRemovedBackend(testing.allocator, src)) orelse return error.TestExpectedRemovedBackend;
        try testing.expectEqualStrings("sokol", r.name);
        try testing.expectError(error.BackendRemoved, check(testing.allocator, src));
    }
    // A live backend package, a third-party one merely NAMED sokol, and a
    // fork or `local:` checkout of labelle-sokol (#990) pass.
    const ok = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"s\", .repo = \"local:../labelle-sokol/\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"sokol\", .repo = \"https://github.com/someone/labelle-sokol.git\", .version = \"0.6.1\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.43.0\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"sokol\", .repo = \"github.com/acme/acme-sokol\", .version = \"1.0.0\" } }",
    };
    for (ok) |src| try testing.expect((try findRemovedBackend(testing.allocator, src)) == null);
}

test "removed backends: every spelling of the removed package's repo is caught (#949)" {
    const hits = [_]struct { repo: []const u8, name: []const u8 }{
        .{ .repo = "https://github.com/labelle-toolkit/labelle-raylib.git", .name = "raylib" },
        .{ .repo = "github.com/labelle-toolkit/labelle-raylib.git", .name = "raylib" },
        .{ .repo = "git+https://github.com/labelle-toolkit/labelle-raylib?ref=main", .name = "raylib" },
        .{ .repo = "git+https://github.com/labelle-toolkit/labelle-raylib.git?ref=v0.4.2", .name = "raylib" },
        .{ .repo = "https://github.com/labelle-toolkit/labelle-raylib#deadbeef", .name = "raylib" },
        .{ .repo = "git+https://github.com/labelle-toolkit/labelle-raylib/?ref=main#frag", .name = "raylib" },
        .{ .repo = "GITHUB.COM/labelle-toolkit/Labelle-Raylib", .name = "raylib" },
        .{ .repo = "https://github.com/labelle-toolkit/LABELLE-SOKOL.GIT", .name = "sokol" },
        .{ .repo = "git://github.com/labelle-toolkit/labelle-sokol.git", .name = "sokol" },
        .{ .repo = "https://github.com/Labelle-Toolkit/labelle-sokol/", .name = "sokol" },
    };
    for (hits) |h| {
        const r = lookupRepo(h.repo) orelse {
            std.debug.print("not caught: {s}\n", .{h.repo});
            return error.TestExpectedRemovedBackend;
        };
        try testing.expectEqualStrings(h.name, r.name);
    }

    const misses = [_][]const u8{
        "https://github.com/labelle-toolkit/labelle-bgfx.git",
        "git+https://github.com/labelle-toolkit/labelle-wgpu?ref=main",
        "github.com/labelle-toolkit/labelle-raylib-extras",
        "github.com/labelle-toolkit/labelle-raylibx.git",
        "github.com/acme/acme-raylib.git",
        // Forks, other hosts and `local:` checkouts are third-party (#990).
        "github.com/acme/labelle-raylib",
        "https://github.com/someone/labelle-sokol.git",
        "gitlab.com/labelle-toolkit/labelle-raylib",
        "local:../labelle-sokol.git/",
        "local:..\\labelle-raylib\\",
        "local:../labelle-raylib",
        // `?ref=labelle-raylib` is a revision, not the repository.
        "git+https://github.com/labelle-toolkit/labelle-bgfx?ref=labelle-raylib",
        "",
    };
    for (misses) |m| {
        if (lookupRepo(m)) |r| {
            std.debug.print("wrongly caught as {s}: {s}\n", .{ r.name, m });
            return error.TestUnexpectedRemovedBackend;
        }
    }
}

test "removed backends: a .git / git+?ref= / mixed-case backend_package fails the project parse (#949)" {
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"https://github.com/labelle-toolkit/labelle-raylib.git\", .version = \"0.4.2\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"git+https://github.com/labelle-toolkit/labelle-raylib?ref=main\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"sokol\", .repo = \"GITHUB.COM/labelle-toolkit/Labelle-Sokol\", .version = \"0.6.1\" } }",
    };
    for (srcs) |src| {
        try testing.expect((try findRemovedBackend(testing.allocator, src)) != null);
    }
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
    try testing.expectError(
        error.BackendRemoved,
        plugin_params.parseProjectConfig(testing.allocator, ".{ .name = \"g\", .backend = .raylib }"),
    );
}

test "removed backends: a fork or local: checkout of labelle-raylib/-sokol parses as an external backend (#990)" {
    const plugin_params = @import("plugin_params.zig");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const srcs = [_][:0]const u8{
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"github.com/acme/labelle-raylib\", .version = \"0.4.2\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"sokol\", .repo = \"local:../labelle-sokol\" } }",
    };
    for (srcs) |src| {
        const cfg = try plugin_params.parseProjectConfig(arena.allocator(), src);
        // `requireManifestIfExternal` still demands its manifest.
        try testing.expect(cfg.backend_package.repo.len != 0);
    }
    // The official repository is still refused.
    try testing.expectError(error.BackendRemoved, plugin_params.parseProjectConfig(
        arena.allocator(),
        ".{ .name = \"g\", .backend_package = .{ .name = \"raylib\", .repo = \"github.com/labelle-toolkit/labelle-raylib\", .version = \"0.4.2\" } }",
    ));
}

test "removed backends: a hint longer than any fixed buffer is written in full (#950)" {
    const long_issue = comptime blk: {
        var digits: [400]u8 = undefined;
        @memset(&digits, '9');
        const frozen = digits;
        break :blk "labelle-assembler#" ++ frozen;
    };
    const hint = try hintAlloc(testing.allocator, .{ .name = "raylib", .replacement = "bgfx", .issue = long_issue });
    defer testing.allocator.free(hint);
    try testing.expect(hint.len > 400);
    try testing.expect(std.mem.indexOf(u8, hint, long_issue) != null);
    try testing.expect(std.mem.endsWith(u8, hint, "labelle-bgfx, in `.backend_package`"));
}
