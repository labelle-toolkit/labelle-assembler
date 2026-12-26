//! `labelle-assembler upgrade backend [version]` — bump the backend pin in
//! `project.labelle` (labelle-cli RFC #471, item D2), and rewrite a project
//! from before `.backend_package` was required (labelle-assembler#1052).
//!
//! ## What it writes
//!
//! * `.backend_package`'s `.version`, in place (or inserted, when the package
//!   omits it). Nothing else in the file changes: comments, ordering, spacing
//!   and every other field keep their bytes. Without a version argument it is
//!   the latest published release of that package, looked up online; offline,
//!   the version has to be given.
//! * A project with the removed `.backend` key, or with no backend at all, is
//!   migrated first (`migrate`): the key becomes the `.backend_package` it
//!   stood for, at the version it resolved to, and a `.tests_backend_package`
//!   is added at the version `labelle test` used. That alone changes nothing
//!   about the build, so it is all a bare run does; a version argument then
//!   also moves the pin. Every other `upgrade` migrates such a project too.
//!
//! ## What it refuses or leaves alone
//!
//! * A version that is not strict `MAJOR.MINOR.PATCH` — refused (exit 2):
//!   `1.2`, `1.2.3.4`, `v1.2.3` and anything else `std.SemanticVersion`
//!   rejects. A valid semver WITH a pre-release or build suffix
//!   (`1.2.3-rc.1`, `1.2.3+b.5`) is written: the fetch path fetches it as the
//!   tag `v1.2.3-rc.1` (assembler#783), and the floor tables judge it as its
//!   `MAJOR.MINOR.PATCH` (`config.parsePin`).
//! * A `local:` / `@` package — it builds from its checkout, so there is no
//!   pin to bump: a no-op without a version, refused with one.
//! * A pin NEWER than the latest release with no version given — never
//!   silently downgraded.
//! * A pairing `version_floors` refuses (a compile break between the
//!   backend and `.core_version`) — refused with the floor's own message,
//!   BEFORE anything is written. A curated floor warns and proceeds, as it
//!   does in `generate`. The judgement runs on the PROSPECTIVE config, the
//!   same way `upgrade core|engine|gfx` does (#739). A backend that states its
//!   own floors is judged by them only when that version is installed;
//!   otherwise `generate` does it after the fetch.
//!
//! Every rewrite is verified before it is written: the new text is parsed
//! again and must resolve to the same backend name and repo, the requested
//! version, and the same core/engine/gfx pins. A rewrite that does not
//! round-trip is refused instead of written.

const std = @import("std");
const config = @import("config.zig");
const version_floors = @import("version_floors.zig");
const provider_requires = @import("provider_requires.zig");
const latest_release = @import("latest_release.zig");
const legacy_backends = @import("legacy_backends.zig");
const removed_backend_key = @import("removed_backend_key.zig");
const plugin_params = @import("plugin_params.zig");

const ProjectConfig = config.ProjectConfig;

pub const Outcome = struct {
    kind: Kind,
    /// The new file content — `.rewrite` only.
    content: []const u8 = "",
    /// One line for the user.
    message: []const u8,
    /// Printed (as warnings) before `message`.
    warnings: []const []const u8 = &.{},
    /// Process exit code for `.refuse`.
    code: u8 = 0,

    pub const Kind = enum { rewrite, noop, refuse };
};

/// What `plan` may ask of the outside world.
pub const Env = struct {
    /// Where a backend's own version floors are read from.
    requires: provider_requires.Source = .tables,
    /// The project has a `tests/` dir, so it needs a tests backend.
    has_tests: bool = false,
    latest: *const fn (arena: std.mem.Allocator, repo: []const u8) latest_release.Error![]const u8 = noLookup,

    fn noLookup(_: std.mem.Allocator, _: []const u8) latest_release.Error![]const u8 {
        return error.LookupFailed;
    }
};

/// Decide what `upgrade backend [requested]` does to `content` (the raw
/// `project.labelle`). No I/O of its own beyond `env`. Every returned slice
/// is owned by `a` (use an arena).
pub fn planWith(a: std.mem.Allocator, content: []const u8, requested: ?[]const u8, env: Env) !Outcome {
    var out = try planBackend(a, content, requested, env);
    if (out.kind == .refuse) return out;
    // One package cannot be in the build at two versions (`generate` refuses
    // it), so tests built on the project's own backend move with it.
    const base = if (out.kind == .rewrite) out.content else content;
    const cfg = try parse(a, base);
    const bp = cfg.backend_package;
    const tests_bp = cfg.tests_backend_package orelse return out;
    if (bp.isLocal() or !bp.samePackage(tests_bp) or std.mem.eql(u8, bp.version, tests_bp.version)) return out;
    const synced = (try rewritePackageVersion(a, base, "tests_backend_package", bp.version)) orelse
        return refuse(a, 1, "could not locate `.tests_backend_package` in project.labelle to rewrite — set its `.version` to \"{s}\" by hand", .{bp.version});
    const after = parse(a, synced) catch null;
    if (after == null or !std.mem.eql(u8, after.?.tests_backend_package.?.version, bp.version) or !std.mem.eql(u8, after.?.backend_package.version, bp.version))
        return refuse(a, 1, "the rewrite of `.tests_backend_package.version` did not parse back to {s} — set it by hand", .{bp.version});
    out.kind = .rewrite;
    out.content = synced;
    out.message = try a.print("{s}; moved `.tests_backend_package`, the same package, to {s}", .{ out.message, bp.version });
    return out;
}

fn planBackend(a: std.mem.Allocator, content: []const u8, requested: ?[]const u8, env: Env) !Outcome {
    if (requested) |v| {
        if (!isStrictSemver(v)) return refuse(a, 2, "'{s}' is not a semantic version — pass MAJOR.MINOR.PATCH (e.g. 1.2.3)", .{v});
    }
    const migrated = migrate(a, content) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CannotMigrate => return refuse(a, 1, "could not rewrite the `.backend` key in project.labelle — name the backend by hand in `.backend_package`", .{}),
    };
    if (migrated) |new_content| {
        const cfg = parse(a, new_content) catch
            return refuse(a, 1, "the rewrite of the `.backend` key did not parse back — name the backend by hand in `.backend_package`", .{});
        const bp = cfg.backend_package;
        if (requested) |v| if (!std.mem.eql(u8, bp.version, v)) {
            var out = try planPackage(a, new_content, cfg, v, env);
            if (out.kind == .rewrite) out.message = try a.print("{s} (and replaced the removed `.backend` key with `.backend_package`)", .{out.message});
            return out;
        };
        return .{
            .kind = .rewrite,
            .content = new_content,
            .warnings = try currentFloorWarnings(a, cfg, env.requires),
            .message = if (bp.isLocal()) try a.print("removed the `.backend` key: `.backend_package` already names '{s}', built from its checkout ('{s}')", .{ bp.name, bp.repo }) else try a.print("named the backend in `.backend_package`: '{s}' {s}, the version this project already used (run it again to move to the latest release)", .{ bp.name, bp.version }),
        };
    }

    const cfg = try parse(a, content);
    // As in a migration: a bare run that has a field to add only adds it, so
    // it moves no version and needs no network.
    // (`.tests_backend_package = null` is there: nothing to add.)
    const only_tests = requested == null and env.has_tests and blk: {
        break :blk (addTestsBackendIfMissing(a, content) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CannotMigrate => null,
        }) != null;
    };
    var out = if (only_tests)
        try noop(a, "left backend package '{s}' as it was{s}", .{ cfg.backendName(), if (cfg.backend_package.isLocal()) "" else " (run it again to move to the latest release)" })
    else
        try planPackage(a, content, cfg, requested, env);
    if (env.has_tests and out.kind != .refuse) {
        const base = if (out.kind == .rewrite) out.content else content;
        const with_tests = addTestsBackendIfMissing(a, base) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CannotMigrate => null,
        };
        if (with_tests) |text| {
            _ = parse(a, text) catch return refuse(a, 1, "adding `.tests_backend_package` did not parse back — add it by hand", .{});
            const warnings = if (out.kind == .noop) try currentFloorWarnings(a, cfg, env.requires) else out.warnings;
            return .{ .kind = .rewrite, .content = text, .warnings = warnings, .message = try a.print("{s}; added `.tests_backend_package`, which `labelle test` needs", .{out.message}) };
        }
    }
    // A no-op writes nothing, but a pairing that is ALREADY below a floor
    // is still worth saying: this is the command the user would reach for.
    if (out.kind == .noop) out.warnings = try currentFloorWarnings(a, cfg, env.requires);
    return out;
}

pub fn plan(a: std.mem.Allocator, content: []const u8, requested: ?[]const u8) !Outcome {
    return planWith(a, content, requested, .{});
}

/// The text of a project that still has the removed `.backend` key, or names
/// no backend, with the packages it resolved to written out; null when it
/// needs no such change. Builds exactly what the project built before.
pub fn migrate(a: std.mem.Allocator, content: []const u8) error{ OutOfMemory, CannotMigrate }!?[]const u8 {
    const shape = try removed_backend_key.find(a, try a.dupeSentinel(u8, content, 0)) orelse return null;
    // A removed backend (sokol, raylib) has no package to write; the parse
    // that follows says so.
    if (shape == .unknown_key) return null;
    const top = topLevel(content) orelse return error.CannotMigrate;
    const has_tests = findField(content, top, "tests_backend_package") != null;
    // `.backend = .null` beside a package: that package is a labelle-null.
    const null_tag = if (findField(content, top, "backend")) |loc| std.mem.eql(u8, fieldValue(content, loc), ".null") else false;

    var out = content;
    if (removed_backend_key.packageFor(shape)) |bp| {
        const pkg = try packageField(a, "backend_package", bp);
        // `.backend_package = null` meant the same as no field: it goes, or
        // takes the package when there is no `.backend` line to do so.
        var base = content;
        var base_top = top;
        const key = findField(content, top, "backend");
        if (findField(content, top, "backend_package")) |loc| if (key != null) {
            base = try dropField(a, content, top, loc);
            base_top = topLevel(base) orelse return error.CannotMigrate;
        };
        if (findField(base, base_top, if (key != null) "backend" else "backend_package")) |loc| {
            // Up to the value's last byte: a last field has no comma, and what
            // follows it may be its comment.
            out = try splice(a, base, loc.name, loc.value + fieldValue(base, loc).len - loc.name, pkg);
        } else {
            out = try insertFieldsAfter(a, content, top, lastSignificant(content, top.open + 1, top.close), &.{pkg});
        }
    } else {
        const loc = findField(content, top, "backend") orelse return error.CannotMigrate;
        out = try dropField(a, content, top, loc);
    }
    if (has_tests) return out;
    return try addTestsBackend(a, out, null_tag);
}

/// `content` with a `.tests_backend_package` after its `.backend_package`;
/// null when it has one. For a project that named its backend all along:
/// nothing in it had to change, except that its tests need this now.
pub fn addTestsBackendIfMissing(a: std.mem.Allocator, content: []const u8) error{ OutOfMemory, CannotMigrate }!?[]const u8 {
    const top = topLevel(content) orelse return null;
    if (findField(content, top, "tests_backend_package") != null) return null;
    if (findField(content, top, "backend_package") == null) return null;
    return try addTestsBackend(a, content, false);
}

/// A headless project's tests build on its own labelle-null (a second version
/// of it would be refused, and a checkout would be left out); any other's on
/// the release the assembler used to pick.
fn addTestsBackend(a: std.mem.Allocator, out: []const u8, null_tag: bool) error{ OutOfMemory, CannotMigrate }![]const u8 {
    const new_top = topLevel(out) orelse return error.CannotMigrate;
    const pkg_loc = findField(out, new_top, "backend_package") orelse return error.CannotMigrate;
    const cfg: ?ProjectConfig = parse(a, out) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null, // the caller's parse reports it
    };
    // An official package is what its repo says, whatever the tag beside it
    // or its name; for any other, those are all there is to go by.
    const headless = if (cfg) |c| blk: {
        if (legacy_backends.of(c.backend_package)) |b| break :blk b == .null;
        break :blk null_tag or std.mem.eql(u8, c.backendName(), "null");
    } else false;
    var tests_dep = legacy_backends.lastDefault(.null);
    // One name, one package: whatever is already called `null` keeps it.
    if (cfg) |c| {
        var n: usize = 0;
        while (nameTaken(c, tests_dep.name)) : (n += 1)
            tests_dep.name = if (n == 0) "headless" else try a.print("headless{d}", .{n + 1});
    }
    const tests_pkg = if (headless)
        try a.print(".tests_backend_package = {s}", .{fieldValue(out, pkg_loc)})
    else
        try packageField(a, "tests_backend_package", tests_dep);
    const anchor = if (pkg_loc.end < new_top.close) pkg_loc.end else lastSignificant(out, new_top.open + 1, new_top.close);
    return try insertFieldsAfter(a, out, new_top, anchor, &.{tests_pkg});
}

fn nameTaken(cfg: ProjectConfig, name: []const u8) bool {
    if (std.mem.eql(u8, cfg.backendName(), name)) return true;
    for (cfg.plugins) |p| if (std.mem.eql(u8, p.name, name)) return true;
    return false;
}

fn packageField(a: std.mem.Allocator, name: []const u8, bp: config.PluginDep) ![]const u8 {
    return a.print(".{s} = .{{ .name = \"{s}\", .repo = \"{s}\", .version = \"{s}\" }}", .{ name, bp.name, bp.repo, bp.version });
}

/// A field's value, without what may follow it (its comment, when it is a last
/// field with no comma).
fn fieldValue(s: []const u8, loc: FieldLoc) []const u8 {
    const last = lastSignificant(s, loc.value, loc.end) orelse return "";
    return s[loc.value .. last + 1];
}

/// Remove a field and its comma: the whole line when nothing else is on it.
/// A trailing comment on that line describes the field, so it goes too.
fn dropField(a: std.mem.Allocator, s: []const u8, top: Span, loc: FieldLoc) ![]const u8 {
    const has_comma = loc.end < top.close;
    const after = if (has_comma) loc.end + 1 else lastSignificant(s, loc.value, loc.end).? + 1;
    const line_start = if (std.mem.lastIndexOfScalar(u8, s[0..loc.name], '\n')) |n| n + 1 else 0;
    const eol = std.mem.indexOfScalarPos(u8, s, after, '\n') orelse s.len;
    const alone = std.mem.trim(u8, s[line_start..loc.name], " \t").len == 0 and eol < top.close and lastSignificant(s, after, eol) == null;
    if (alone) return splice(a, s, line_start, eol + 1 - line_start, "");
    var end = after;
    while (end < s.len and s[end] == ' ') end += 1;
    return splice(a, s, loc.name, end - loc.name, "");
}

fn currentFloorWarnings(a: std.mem.Allocator, cfg: ProjectConfig, src: provider_requires.Source) ![]const []const u8 {
    // A pre-release pin already in the file is judged as its
    // MAJOR.MINOR.PATCH by the table itself (`config.parsePin`), not skipped.
    var warnings: std.ArrayList([]const u8) = .empty;
    const requires = src.requires(a, cfg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BackendManifestParseError => blk: {
            try warnings.append(a, try a.print("the installed backend '{s}' has a backend.manifest.v2.zon that cannot be read or does not parse; its own version requirements were not checked", .{cfg.backendName()}));
            break :blk null;
        },
    };
    const v = version_floors.verdictWith(cfg, requires) catch return warnings.items;
    if (v.backend) |b| {
        var buf: [512]u8 = undefined;
        try warnings.append(a, try a.print("this project's current backend/core pairing already trips a floor: {s}", .{b.describe(&buf)}));
    }
    if (v.trio) |t| {
        var buf: [1024]u8 = undefined;
        try warnings.append(a, try a.print("this project's core/engine/gfx pins already trip a floor: {s}", .{t.describe(&buf)}));
    }
    if (v.platform) |p| {
        var buf: [512]u8 = undefined;
        try warnings.append(a, try a.print("this project's backend already trips a platform floor: {s}", .{p.describe(&buf)}));
    }
    if (v.core_backend) |c| {
        var buf: [512]u8 = undefined;
        try warnings.append(a, try a.print("this project's backend is already below what its core needs: {s}", .{c.describe(&buf)}));
    }
    inline for (.{ v.minimum_backend, v.minimum_engine }) |opt| {
        if (opt) |m| {
            var buf: [512]u8 = undefined;
            try warnings.append(a, try a.print("this project is already below a minimum supported release: {s}", .{m.describe(&buf)}));
        }
    }
    return warnings.items;
}

fn planPackage(a: std.mem.Allocator, content: []const u8, cfg: ProjectConfig, requested: ?[]const u8, env: Env) !Outcome {
    const bp = cfg.backend_package;
    if (bp.isLocal()) {
        if (requested != null) return refuse(a, 2, "backend package '{s}' is a local checkout ('{s}'): it builds from that directory, so there is no version to pin. Point `.repo` at a remote first", .{ bp.name, bp.repo });
        return noop(a, "backend package '{s}' is a local checkout ('{s}') — left unchanged", .{ bp.name, bp.repo });
    }
    const target = requested orelse blk: {
        // A branch or a commit is a deliberate choice; it is not looked up.
        const cur = if (bp.version.len == 0) null else std.SemanticVersion.parse(bp.version) catch
            return noop(a, "backend package '{s}' is pinned to '{s}', not a semantic version — left unchanged. Pass a version to replace it: upgrade backend <version>", .{ bp.name, bp.version });
        const latest = env.latest(a, bp.repo) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LookupFailed => return refuse(a, 1, "could not look up the latest release of {s} — pass the version yourself: upgrade backend <version>", .{bp.repo}),
        };
        if (std.mem.eql(u8, bp.version, latest)) return noop(a, "backend package '{s}' is already at {s}, the latest release", .{ bp.name, latest });
        if (cur) |c| if (c.order(std.SemanticVersion.parse(latest) catch return refuse(a, 1, "refusing to write '{s}': not a semantic version", .{latest})) != .lt)
            return noop(a, "backend package '{s}' {s} is newer than the latest release {s} — left unchanged (never downgraded; pass a version to set one explicitly)", .{ bp.name, bp.version, latest });
        break :blk latest;
    };
    if (std.mem.eql(u8, bp.version, target)) return noop(a, "backend package '{s}' is already at {s}", .{ bp.name, target });

    var prospective = cfg;
    prospective.backend_package.version = target;
    var warnings: std.ArrayList([]const u8) = .empty;
    if (try floorGate(a, prospective, &warnings, env.requires)) |r| return r;

    const new_content = (try rewritePackageVersion(a, content, "backend_package", target)) orelse
        return refuse(a, 1, "could not locate `.backend_package` in project.labelle to rewrite — set its `.version` to \"{s}\" by hand", .{target});
    if (!try roundTrips(a, cfg, new_content, target)) return refuse(a, 1, "the rewrite of `.backend_package.version` did not parse back to {s} — set it by hand", .{target});
    return .{
        .kind = .rewrite,
        .content = new_content,
        .warnings = warnings.items,
        .message = try a.print("backend package '{s}' {s} -> {s}", .{ bp.name, if (bp.version.len == 0) "(no version)" else bp.version, target }),
    };
}

/// Judge the PROSPECTIVE pins. A backend/core compile break refuses with
/// the floor's own diagnostic; a curated floor warns. The trio is not moved
/// by this command, so a trio already below a floor only warns (the
/// `upgrade cli` rule in `cmdUpgrade`).
fn floorGate(a: std.mem.Allocator, prospective: ProjectConfig, warnings: *std.ArrayList([]const u8), src: provider_requires.Source) !?Outcome {
    const requires = src.requires(a, prospective) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BackendManifestParseError => return try refuse(a, 2, "backend package '{s}' {s} is in the cache, but its backend.manifest.v2.zon cannot be read or does not parse. Choose another version", .{ prospective.backendName(), prospective.backend_package.version }),
    };
    const v = version_floors.verdictWith(prospective, requires) catch |err| return try refuse(a, 2, "version pins: {s}", .{@errorName(err)});
    if (v.backend) |b| {
        var buf: [512]u8 = undefined;
        const msg = try a.dupe(u8, b.describe(&buf));
        switch (b.severity) {
            .compile_break => return try refuse(
                a,
                2,
                "{s} Upgrade core first (labelle-assembler upgrade core {s}{s}), or choose a backend version this core supports",
                // `upgrade all` writes this assembler's core, which a
                // backend's own floor can be above (#1054 review).
                .{ msg, b.recommended_core, if (config.pinAtLeast(config.CORE_VERSION, b.recommended_core) catch false) ", or upgrade all" else "" },
            ),
            .curated => try warnings.append(a, msg),
        }
    }
    if (v.trio) |t| {
        var buf: [1024]u8 = undefined;
        try warnings.append(a, try a.print("this project's core/engine/gfx pins already trip a floor (this upgrade changes none of them): {s}", .{t.describe(&buf)}));
    }
    // The backend version this upgrade writes decides the platform floors
    // (labelle-bgfx#303): refuse, as for a core compile break.
    if (v.platform) |p| {
        var buf: [512]u8 = undefined;
        const msg = try a.dupe(u8, p.describe(&buf));
        const free_below = p.backend_at_least orelse return try refuse(a, 2, "{s} Upgrade that pin first", .{msg});
        return try refuse(a, 2, "{s} Upgrade that pin first, or choose a backend version below {s}", .{ msg, free_below });
    }
    // The backend version this upgrade writes is below what the core needs
    // (labelle-core#90): refuse.
    if (v.core_backend) |c| {
        var buf: [512]u8 = undefined;
        const msg = try a.dupe(u8, c.describe(&buf));
        return try refuse(a, 2, "{s} Choose labelle-{s} {s} or newer", .{ msg, c.backend, c.floor });
    }
    // The backend version this upgrade writes is below the minimum
    // supported release (#986): refuse.
    if (v.minimum_backend) |m| {
        var buf: [512]u8 = undefined;
        return try refuse(a, 2, "{s}", .{try a.dupe(u8, m.describe(&buf))});
    }
    // The engine is not moved by this command: warn, as for the trio.
    if (v.minimum_engine) |m| {
        var buf: [512]u8 = undefined;
        try warnings.append(a, try a.print("this project's engine is below its minimum supported release (this upgrade does not change it): {s}", .{m.describe(&buf)}));
    }
    return null;
}

/// Strict semver 2.0.0: exactly MAJOR.MINOR.PATCH, optionally
/// `-pre.release` and/or `+build`; no `v` prefix, no 4th numeric component,
/// no `X.Y` abbreviation. Also a version the fetch path fetches as its tag
/// (`config.isTagVersion`, #783): `std.SemanticVersion.parse` alone takes a
/// numeric core like `1_0.2.3`, which the fetch path would clone as a
/// verbatim branch — so such a pin is never written.
pub fn isStrictSemver(v: []const u8) bool {
    _ = std.SemanticVersion.parse(v) catch return false;
    return config.isTagVersion(v);
}

/// Strict semver with NO pre-release/build suffix.
pub fn isRelease(v: []const u8) bool {
    const sv = std.SemanticVersion.parse(v) catch return false;
    return sv.pre == null and sv.build == null;
}

fn roundTrips(a: std.mem.Allocator, before: ProjectConfig, new_content: []const u8, target: []const u8) !bool {
    const after = parse(a, new_content) catch return false;
    const bp = after.backend_package;
    const want = before.backend_package;
    return std.mem.eql(u8, bp.version, target) and
        std.mem.eql(u8, bp.name, want.name) and
        std.mem.eql(u8, bp.repo, want.repo) and
        std.mem.eql(u8, after.core_version, before.core_version) and
        std.mem.eql(u8, after.engine_version, before.engine_version) and
        std.mem.eql(u8, after.gfx_version, before.gfx_version) and
        after.plugins.len == before.plugins.len;
}

fn parse(a: std.mem.Allocator, content: []const u8) !ProjectConfig {
    return plugin_params.parseProjectConfig(a, try a.dupeSentinel(u8, content, 0));
}

fn noop(a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !Outcome {
    return .{ .kind = .noop, .message = try a.print(fmt, args) };
}

fn refuse(a: std.mem.Allocator, code: u8, comptime fmt: []const u8, args: anytype) !Outcome {
    return .{ .kind = .refuse, .code = code, .message = try a.print(fmt, args) };
}

pub fn hasTestsDir(a: std.mem.Allocator, project_dir: []const u8) bool {
    const dir = std.fs.path.join(a, &.{ project_dir, "tests" }) catch return false;
    return @import("cache.zig").isDirectory(dir);
}

/// Run it: print, and write `project.labelle` on a rewrite. Returns the
/// exit code.
pub fn run(a: std.mem.Allocator, io: std.Io, labelle_path: []const u8, content: []const u8, requested: ?[]const u8) u8 {
    const project_dir = std.fs.path.dirname(labelle_path) orelse ".";
    const out = planWith(a, content, requested, .{ .requires = .{ .installed = project_dir }, .has_tests = hasTestsDir(a, project_dir), .latest = latest_release.lookup }) catch |err| {
        std.log.err("labelle-assembler upgrade backend: {s}", .{@errorName(err)});
        return 1;
    };
    for (out.warnings) |w| std.log.warn("labelle-assembler upgrade backend: {s}", .{w});
    switch (out.kind) {
        .noop => {
            std.log.info("labelle-assembler upgrade backend: {s}", .{out.message});
            return 0;
        },
        .refuse => {
            std.log.err("labelle-assembler upgrade backend: {s} — project.labelle left unchanged", .{out.message});
            return out.code;
        },
        .rewrite => {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = labelle_path, .data = out.content }) catch {
                std.log.err("labelle-assembler upgrade backend: could not write '{s}'", .{labelle_path});
                return 1;
            };
            std.log.info("labelle-assembler: {s}", .{out.message});
            std.log.info("  run 'labelle generate' to regenerate build files", .{});
            return 0;
        },
    }
}

// ── minimal ZON text editing ─────────────────────────────────────────
//
// `project.labelle` is hand-written, so this edits bytes, never
// re-serializes: comments, strings and nesting are skipped while scanning,
// and only field positions (after `{` or `,`) are matched, so a comment,
// a string or an enum literal that spells `.backend_package` is never
// mistaken for the field.

/// Index of the character following the comment starting at `i`, or null
/// when no comment starts there.
fn skipComment(s: []const u8, i: usize) ?usize {
    if (i + 1 < s.len and s[i] == '/' and s[i + 1] == '/') {
        return std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
    }
    return null;
}

/// Index just past the string literal starting at `i` (a `"…"` string, a
/// `\\` multiline-string line, or a `'…'` char literal), or null when none
/// starts there.
fn skipString(s: []const u8, i: usize) ?usize {
    const c = s[i];
    if (c == '\\' and i + 1 < s.len and s[i + 1] == '\\') {
        return std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
    }
    if (c != '"' and c != '\'') return null;
    var k = i + 1;
    while (k < s.len) : (k += 1) {
        if (s[k] == '\\') {
            k += 1;
            continue;
        }
        if (s[k] == c) return k + 1;
        if (s[k] == '\n') return k;
    }
    return s.len;
}

/// The `}` matching the `{` at `open`.
fn matchBrace(s: []const u8, open: usize) ?usize {
    var depth: usize = 0;
    var i = open;
    while (i < s.len) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (skipString(s, i)) |n| {
            i = n;
            continue;
        }
        switch (s[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i;
            },
            else => {},
        }
        i += 1;
    }
    return null;
}

const Span = struct { open: usize, close: usize };

/// The top-level `.{ … }`.
fn topLevel(s: []const u8) ?Span {
    var i: usize = 0;
    while (i < s.len) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (s[i] == '{') return .{ .open = i, .close = matchBrace(s, i) orelse return null };
        i += 1;
    }
    return null;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn skipSpaceAndComments(s: []const u8, from: usize, to: usize) usize {
    var i = from;
    while (i < to) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (!std.ascii.isWhitespace(s[i])) return i;
        i += 1;
    }
    return to;
}

/// Where the value of field `.name` (directly inside `span`) starts, and
/// where its field ends (the index of the `,` that terminates it, or
/// `span.close` when it is the last field without a trailing comma).
const FieldLoc = struct { name: usize, value: usize, end: usize };

fn findField(s: []const u8, span: Span, name: []const u8) ?FieldLoc {
    var depth: usize = 0;
    var prev_sig: u8 = '{';
    var i = span.open + 1;
    while (i < span.close) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (skipString(s, i)) |n| {
            prev_sig = '"';
            i = n;
            continue;
        }
        const c = s[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        if (c == '{') depth += 1;
        if (c == '}') depth -= 1;
        if (depth == 0 and c == '.' and (prev_sig == '{' or prev_sig == ',')) {
            const id_end = i + 1 + name.len;
            if (id_end <= span.close and std.mem.eql(u8, s[i + 1 .. id_end], name) and (id_end == span.close or !isIdentChar(s[id_end]))) {
                const eq = skipSpaceAndComments(s, id_end, span.close);
                if (eq < span.close and s[eq] == '=') {
                    const value = skipSpaceAndComments(s, eq + 1, span.close);
                    return .{ .name = i, .value = value, .end = fieldEnd(s, value, span.close) };
                }
            }
        }
        prev_sig = c;
        i += 1;
    }
    return null;
}

/// The `,` ending the field whose value starts at `from`, or `close`.
fn fieldEnd(s: []const u8, from: usize, close: usize) usize {
    var depth: usize = 0;
    var i = from;
    while (i < close) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (skipString(s, i)) |n| {
            i = n;
            continue;
        }
        switch (s[i]) {
            '{' => depth += 1,
            '}' => depth -= 1,
            ',' => if (depth == 0) return i,
            else => {},
        }
        i += 1;
    }
    return close;
}

/// Last significant (not whitespace, not comment) byte in `[from, to)`.
fn lastSignificant(s: []const u8, from: usize, to: usize) ?usize {
    var last: ?usize = null;
    var i = from;
    while (i < to) {
        if (skipComment(s, i)) |n| {
            i = n;
            continue;
        }
        if (skipString(s, i)) |n| {
            last = n - 1;
            i = n;
            continue;
        }
        if (!std.ascii.isWhitespace(s[i])) last = i;
        i += 1;
    }
    return last;
}

fn lineIndent(s: []const u8, idx: usize) []const u8 {
    const start = if (std.mem.lastIndexOfScalar(u8, s[0..idx], '\n')) |n| n + 1 else 0;
    var e = start;
    while (e < s.len and (s[e] == ' ' or s[e] == '\t')) e += 1;
    return s[start..e];
}

fn splice(a: std.mem.Allocator, s: []const u8, at: usize, drop: usize, insert: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ s[0..at], insert, s[at + drop ..] });
}

/// `content` with `field` (`.name = value`, no comma) after the last field of
/// its top-level struct, or null when there is no such struct.
pub fn appendField(a: std.mem.Allocator, content: []const u8, field: []const u8) !?[]const u8 {
    const top = topLevel(content) orelse return null;
    return try insertFieldsAfter(a, content, top, lastSignificant(content, top.open + 1, top.close), &.{field});
}

/// Insert `fields` into the struct `span`, after the field that ends at
/// `anchor` (a `,`, or the struct's last significant byte), matching the
/// struct's layout: one line per field, indented like the anchor's line,
/// in a multi-line struct; `, a, b` on a single line.
fn insertFieldsAfter(a: std.mem.Allocator, s: []const u8, span: Span, anchor: ?usize, fields: []const []const u8) ![]const u8 {
    const multiline = std.mem.indexOfScalar(u8, s[span.open..span.close], '\n') != null;
    var buf: std.ArrayList(u8) = .empty;
    const last = anchor orelse {
        // An empty struct.
        if (multiline) {
            const indent = try a.print("{s}    ", .{lineIndent(s, span.close)});
            for (fields) |f| try buf.print(a, "\n{s}{s},", .{ indent, f });
        } else {
            for (fields) |f| try buf.print(a, " {s},", .{f});
            try buf.append(a, ' ');
        }
        return splice(a, s, span.open + 1, 0, buf.items);
    };
    const needs_comma = s[last] != ',';
    if (!multiline) {
        // After the struct's last field (no comma): `, a, b`. After a
        // field's comma (mid-struct, or a trailing comma): ` a, b,`.
        for (fields, 0..) |f, n| {
            if (needs_comma or n > 0) try buf.append(a, ',');
            try buf.print(a, " {s}", .{f});
        }
        if (!needs_comma) try buf.append(a, ',');
        return splice(a, s, last + 1, 0, buf.items);
    }
    // Another field follows the anchor's comma on the SAME line
    // (`.backend = .bgfx, .title = "T"`): insert right after the comma, in
    // the line — `, a, b,` then the existing field — so every separator
    // stays valid whatever that line ends with.
    const eol = @min(std.mem.indexOfScalarPos(u8, s, last, '\n') orelse span.close, span.close);
    if (!needs_comma and lastSignificant(s, last + 1, eol) != null) {
        for (fields) |f| try buf.print(a, " {s},", .{f});
        return splice(a, s, last + 1, 0, buf.items);
    }
    // After the anchor's LINE, so a trailing `// comment` stays where it is.
    const indent = lineIndent(s, last);
    for (fields) |f| try buf.print(a, "\n{s}{s},", .{ indent, f });
    const with_fields = try splice(a, s, eol, 0, buf.items);
    if (!needs_comma) return with_fields;
    return splice(a, with_fields, last + 1, 0, ",");
}

/// Rewrite (or insert) `.version` inside the top-level `.backend_package`.
/// Null when there is no `.backend_package = .{ … }` to edit.
fn rewritePackageVersion(a: std.mem.Allocator, s: []const u8, key: []const u8, version: []const u8) !?[]const u8 {
    const top = topLevel(s) orelse return null;
    const loc = findField(s, top, key) orelse return null;
    // `.{`
    if (loc.value + 1 >= s.len or s[loc.value] != '.') return null;
    const open = skipSpaceAndComments(s, loc.value + 1, top.close);
    if (open >= top.close or s[open] != '{') return null;
    const pkg: Span = .{ .open = open, .close = matchBrace(s, open) orelse return null };
    if (findField(s, pkg, "version")) |v| {
        if (s[v.value] != '"') return null; // not a plain string literal
        const end = skipString(s, v.value).?;
        if (end < 2 or s[end - 1] != '"') return null;
        return try splice(a, s, v.value + 1, end - 1 - (v.value + 1), version);
    }
    const field = try a.print(".version = \"{s}\"", .{version});
    return try insertFieldsAfter(a, s, pkg, lastSignificant(s, pkg.open + 1, pkg.close), &.{field});
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

const Arena = struct {
    state: std.heap.ArenaAllocator,
    fn init() Arena {
        return .{ .state = std.heap.ArenaAllocator.init(testing.allocator) };
    }
    fn deinit(self: *Arena) void {
        self.state.deinit();
    }
    fn a(self: *Arena) std.mem.Allocator {
        return self.state.allocator();
    }
};

const null_default = legacy_backends.lastDefault(.null).version;
const bgfx_default = legacy_backends.lastDefault(.bgfx).version;

/// The latest releases these tests see: the versions `lastDefault` names.
fn fakeLatest(arena: std.mem.Allocator, repo: []const u8) latest_release.Error![]const u8 {
    const b = legacy_backends.of(.{ .name = "x", .repo = repo }) orelse return error.LookupFailed;
    return arena.dupe(u8, legacy_backends.lastDefault(b).version);
}

fn planLatest(a: std.mem.Allocator, content: []const u8, requested: ?[]const u8) !Outcome {
    return planWith(a, content, requested, .{ .latest = fakeLatest });
}

/// Apply the plan and return the resulting file (the input on a no-op).
fn applied(a: std.mem.Allocator, content: []const u8, requested: ?[]const u8) ![]const u8 {
    const out = try planLatest(a, content, requested);
    return switch (out.kind) {
        .rewrite => out.content,
        .noop => content,
        .refuse => error.TestUnexpectedRefusal,
    };
}

test "migrate: .backend = .<tag> becomes the package it stood for, in place, comments kept (#1052)" {
    var ar = Arena.init();
    defer ar.deinit();
    const src =
        \\// my game
        \\.{
        \\    .name = "g",
        \\    .backend = .bgfx, // the renderer
        \\    .title = "T",
        \\}
        \\
    ;
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    try testing.expectEqualStrings(
        \\// my game
        \\.{
        \\    .name = "g",
        \\    .backend_package = .{ .name = "bgfx", .repo = "github.com/labelle-toolkit/labelle-bgfx", .version = "0.59.2" }, // the renderer
        \\    .tests_backend_package = .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.5.0" },
        \\    .title = "T",
        \\}
        \\
    , out.content);
    // Migrated once, it is an ordinary project: nothing left to do.
    try testing.expectEqual(Outcome.Kind.noop, (try planLatest(ar.a(), out.content, null)).kind);
    try testing.expect((try migrate(ar.a(), out.content)) == null);
}

test "migrate: a .backend beside a .backend_package is only dropped, with its line (#1052)" {
    var ar = Arena.init();
    defer ar.deinit();
    const src =
        \\.{
        \\    .name = "g",
        \\    .backend = .bgfx,
        \\    // Pinned for the video decoder.
        \\    .backend_package = .{
        \\        .name = "bgfx",
        \\        .repo = "github.com/labelle-toolkit/labelle-bgfx",
        \\        .version = "0.61.0",
        \\    },
        \\    .title = "T",
        \\}
        \\
    ;
    try testing.expectEqualStrings(
        \\.{
        \\    .name = "g",
        \\    // Pinned for the video decoder.
        \\    .backend_package = .{
        \\        .name = "bgfx",
        \\        .repo = "github.com/labelle-toolkit/labelle-bgfx",
        \\        .version = "0.61.0",
        \\    },
        \\    .tests_backend_package = .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.5.0" },
        \\    .title = "T",
        \\}
        \\
    , (try migrate(ar.a(), src)).?);
}

test "migrate: no backend at all meant bgfx; one-line files and a last field stay valid (#1052)" {
    var ar = Arena.init();
    defer ar.deinit();
    for ([_][]const u8{
        ".{ .name = \"g\" }",
        ".{ .name = \"g\", .backend = .bgfx }",
        ".{ .backend = .bgfx, .name = \"g\" }",
        ".{ .name = \"g\", .backend = .bgfx, }",
        ".{\n    .backend = .bgfx, .name = \"g\",\n}\n",
        ".{\n    .name = \"g\",\n    .backend = .bgfx\n}\n",
        ".{\n    .name = \"g\", // no backend\n}\n",
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" } }",
        ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }, .backend = .bgfx }",
        ".{\n    .name = \"g\",\n    .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" },\n    .backend = .bgfx,\n}\n",
        ".{\n    .name = \"g\",\n    .backend = .bgfx, .title = \"T\" // t\n}\n",
        ".{\n    .name = \"g\",\n    .backend = .bgfx // renderer\n}\n",
        ".{\n    .backend = .bgfx, .layers = .{\n        .{ .name = \"hud\", .order = 0, .space = .screen },\n    },\n    .name = \"g\",\n}\n",
    }) |src| {
        const new = (try migrate(ar.a(), src)).?;
        const cfg = parse(ar.a(), new) catch |err| {
            std.debug.print("does not parse back:\n{s}\nfrom:\n{s}\n", .{ new, src });
            return err;
        };
        try testing.expectEqualStrings("0.59.2", cfg.backend_package.version);
        try testing.expectEqualStrings("null", cfg.tests_backend_package.?.name);
        try testing.expectEqualStrings("g", cfg.name);
    }
}

test "migrate: `.backend_package = null` was no package (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    for ([_][]const u8{
        ".{ .name = \"g\", .backend_package = null }",
        ".{ .name = \"g\", .backend = .bgfx, .backend_package = null }",
        ".{ .name = \"g\", .backend_package = null, .backend = .bgfx }",
        ".{\n    .name = \"g\",\n    .backend_package = null, // none\n    .backend = .bgfx, // mine\n}\n",
        ".{\n    .name = \"g\",\n    .backend = .bgfx,\n    .backend_package = null // none\n}\n",
    }) |src| {
        const cfg = try parse(ar.a(), (try migrate(ar.a(), src)).?);
        try testing.expectEqualStrings("0.59.2", cfg.backend_package.version);
        try testing.expectEqualStrings("null", cfg.tests_backend_package.?.name);
    }
}

test "a headless project's tests build on its own labelle-null (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const checkout = ".{ .name = \"null\", .repo = \"local:../labelle-null\" }";
    const forked = ".{ .name = \"headless\", .repo = \"github.com/me/headless\", .version = \"1.0.0\" }";
    const by_tag = try parse(ar.a(), (try migrate(ar.a(), ".{ .name = \"g\", .backend = .null, .backend_package = " ++ forked ++ " }")).?);
    try testing.expectEqualStrings("github.com/me/headless", by_tag.tests_backend_package.?.repo);
    const by_name = try parse(ar.a(), (try migrate(ar.a(), ".{ .name = \"g\", .backend = .null, .backend_package = " ++ checkout ++ " }")).?);
    try testing.expectEqualStrings("local:../labelle-null", by_name.tests_backend_package.?.repo);
    const no_key = try parse(ar.a(), (try addTestsBackendIfMissing(ar.a(), ".{ .name = \"g\", .backend_package = " ++ checkout ++ " }")).?);
    try testing.expectEqualStrings("local:../labelle-null", no_key.tests_backend_package.?.repo);
    // The official package under another name.
    const renamed = try parse(ar.a(), (try addTestsBackendIfMissing(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"headless\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.6.0\" } }")).?);
    try testing.expectEqualStrings("headless", renamed.tests_backend_package.?.name);
    try testing.expectEqualStrings("0.6.0", renamed.tests_backend_package.?.version);
}

test "upgrade backend moves a tests backend that is the same package with it (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const Local = struct {
        fn latest(_: std.mem.Allocator, _: []const u8) latest_release.Error![]const u8 {
            return "0.6.0";
        }
    };
    const pkg = ".{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" }";
    const src = ".{ .name = \"g\", .backend_package = " ++ pkg ++ ", .tests_backend_package = " ++ pkg ++ " }";
    const from_key = ".{ .name = \"g\", .backend = .null }";
    for ([_]struct { []const u8, ?[]const u8 }{ .{ src, null }, .{ src, "0.6.0" }, .{ from_key, "0.6.0" } }) |case| {
        const out = try planWith(ar.a(), case[0], case[1], .{ .latest = Local.latest });
        try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
        const cfg = try parse(ar.a(), out.content);
        try testing.expectEqualStrings("0.6.0", cfg.backend_package.version);
        try testing.expectEqualStrings("0.6.0", cfg.tests_backend_package.?.version);
    }
    // Already apart: brought together even when the backend stays.
    const apart = try std.mem.replaceOwned(u8, ar.a(), src, ".backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" }, .tests", ".backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.6.0\" }, .tests");
    const joined = try planWith(ar.a(), apart, null, .{ .latest = Local.latest });
    try testing.expectEqualStrings("0.6.0", (try parse(ar.a(), joined.content)).tests_backend_package.?.version);
    // Another package stays where it is.
    const mixed = try planWith(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }, .tests_backend_package = " ++ pkg ++ " }", "0.62.0", .{});
    try testing.expectEqualStrings("0.5.0", (try parse(ar.a(), mixed.content)).tests_backend_package.?.version);
}

test "a bare upgrade backend that adds the tests backend moves no version and needs no network (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" } }";
    const bare = try planWith(ar.a(), src, null, .{ .has_tests = true });
    try testing.expectEqual(Outcome.Kind.rewrite, bare.kind);
    const cfg = try parse(ar.a(), bare.content);
    try testing.expectEqualStrings("0.59.2", cfg.backend_package.version);
    try testing.expectEqualStrings("null", cfg.tests_backend_package.?.name);
    // With a version, both.
    const both = try parse(ar.a(), (try planWith(ar.a(), src, "0.62.0", .{ .has_tests = true })).content);
    try testing.expectEqualStrings("0.62.0", both.backend_package.version);
    try testing.expect(both.tests_backend_package != null);
}

test "the tests backend a project is given: unusual cases (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const bgfx = ".{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }";
    // The package won over the tag beside it.
    const tagged = try parse(ar.a(), (try migrate(ar.a(), ".{ .name = \"g\", .backend = .null, .backend_package = " ++ bgfx ++ " }")).?);
    try testing.expectEqualStrings("null", tagged.tests_backend_package.?.name);
    // A plugin has the name.
    const plugin = try parse(ar.a(), (try addTestsBackendIfMissing(ar.a(), ".{ .name = \"g\", .backend_package = " ++ bgfx ++ ", .plugins = .{ .{ .name = \"null\", .repo = \"github.com/me/null\", .version = \"1.0.0\" } } }")).?);
    try testing.expectEqualStrings("headless", plugin.tests_backend_package.?.name);
    // So has the backend, and a plugin has the next one.
    const both = try parse(ar.a(), (try addTestsBackendIfMissing(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }, .plugins = .{ .{ .name = \"headless\", .repo = \"github.com/me/h\", .version = \"1.0.0\" } } }")).?);
    try testing.expectEqualStrings("headless2", both.tests_backend_package.?.name);
    // An explicit null is a choice, and does not hold the backend back.
    const opted_out = try planWith(ar.a(), ".{ .name = \"g\", .tests_backend_package = null, .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.58.0\" } }", null, .{ .has_tests = true, .latest = fakeLatest });
    const cfg = try parse(ar.a(), opted_out.content);
    try testing.expectEqualStrings(bgfx_default, cfg.backend_package.version);
    try testing.expect(cfg.tests_backend_package == null);
    // A checkout has no version to talk about.
    const local = try planWith(ar.a(), ".{ .name = \"g\", .backend = .wgpu, .backend_package = .{ .name = \"wgpu\", .repo = \"local:../w\" } }", null, .{});
    try testing.expect(std.mem.indexOf(u8, local.message, "run it again") == null);
    try testing.expect(std.mem.indexOf(u8, local.message, "local:../w") != null);
}

test "packages in different subdirs of one repo keep their own versions (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const out = try planWith(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"b\", .repo = \"github.com/me/b\", .version = \"1.0.0\", .subdir = \"x\" }, .tests_backend_package = .{ .name = \"b\", .repo = \"github.com/me/b\", .version = \"1.0.0\", .subdir = \"y\" } }", "2.0.0", .{});
    try testing.expectEqualStrings("1.0.0", (try parse(ar.a(), out.content)).tests_backend_package.?.version);
}

test "migrate keeps the comment after a last .backend with no comma (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const alone = (try migrate(ar.a(), ".{\n    .name = \"g\",\n    .backend = .bgfx // renderer\n}\n")).?;
    try testing.expect(std.mem.indexOf(u8, alone, "\"0.59.2\" }, // renderer\n") != null);
    _ = try parse(ar.a(), alone);
    // Beside a package, the line goes and the struct stays valid.
    const pkg = ".backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }";
    const beside = (try migrate(ar.a(), ".{\n    .name = \"g\",\n    " ++ pkg ++ ", // mine\n    .backend = .bgfx // renderer\n}\n")).?;
    try testing.expect(std.mem.indexOf(u8, beside, "// mine\n") != null);
    try testing.expect(std.mem.indexOf(u8, beside, ".backend = ") == null);
    _ = try parse(ar.a(), beside);
}

test "a project that already named its backend gets a tests backend from any upgrade, if it has tests (#1056 review)" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" } }";
    const out = try planWith(ar.a(), src, null, .{ .latest = fakeLatest, .has_tests = true });
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    const cfg = try parse(ar.a(), out.content);
    try testing.expectEqualStrings("0.5.0", cfg.tests_backend_package.?.version);
    try testing.expectEqualStrings("0.59.2", cfg.backend_package.version);
    try testing.expectEqual(Outcome.Kind.noop, (try planWith(ar.a(), out.content, null, .{ .latest = fakeLatest, .has_tests = true })).kind);
    // No tests to run: left alone.
    try testing.expectEqual(Outcome.Kind.noop, (try planWith(ar.a(), src, null, .{ .latest = fakeLatest })).kind);
}

test "upgrade backend <version> on an old project migrates and moves the pin in one go (#1052)" {
    var ar = Arena.init();
    defer ar.deinit();
    const out = try planLatest(ar.a(), ".{ .name = \"g\", .backend = .null }", "0.99.0");
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    const cfg = try parse(ar.a(), out.content);
    try testing.expectEqualStrings("0.99.0", cfg.backend_package.version);
    // The same package, so it moves too.
    try testing.expectEqualStrings("0.99.0", cfg.tests_backend_package.?.version);
}

test "upgrade backend: offline with no version is refused and says to pass one (#1052)" {
    var ar = Arena.init();
    defer ar.deinit();
    const out = try plan(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.58.0\" } }", null);
    try testing.expectEqual(Outcome.Kind.refuse, out.kind);
    try testing.expect(std.mem.indexOf(u8, out.message, "pass the version yourself") != null);
}

test "upgrade backend: an explicit first-party package is bumped in place to the latest release; only the version bytes change" {
    var ar = Arena.init();
    defer ar.deinit();
    const src =
        \\.{
        \\    .name = "g",
        \\    // pinned for the android fix
        \\    .backend_package = .{
        \\        .name = "null",
        \\        .repo = "github.com/labelle-toolkit/labelle-null", // official
        \\        .version = "0.2.0",
        \\    },
        \\}
        \\
    ;
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    const want = try std.mem.replaceOwned(u8, ar.a(), src, "\"0.2.0\"", "\"" ++ null_default ++ "\"");
    try testing.expectEqualStrings(want, out.content);
    // An explicit version works the same way.
    const pinned = try planLatest(ar.a(), src, "0.7.0");
    try testing.expectEqualStrings(try std.mem.replaceOwned(u8, ar.a(), src, "\"0.2.0\"", "\"0.7.0\""), pinned.content);
}

test "upgrade backend: an explicit package without .version gets one inserted" {
    var ar = Arena.init();
    defer ar.deinit();
    const single = ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\" } }";
    const out = try planLatest(ar.a(), single, "0.8.0");
    try testing.expectEqualStrings(
        ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.8.0\" } }",
        out.content,
    );
    const multi =
        \\.{
        \\    .name = "g",
        \\    .backend_package = .{
        \\        .name = "null",
        \\        .repo = "github.com/labelle-toolkit/labelle-null" // no trailing comma
        \\    },
        \\}
    ;
    const m = try planLatest(ar.a(), multi, "0.8.0");
    try testing.expectEqualStrings(
        \\.{
        \\    .name = "g",
        \\    .backend_package = .{
        \\        .name = "null",
        \\        .repo = "github.com/labelle-toolkit/labelle-null", // no trailing comma
        \\        .version = "0.8.0",
        \\    },
        \\}
    , m.content);
}

test "upgrade backend: an explicit pin newer than the latest release is never downgraded without a version" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"9.0.0\" } }";
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.noop, out.kind);
    try testing.expect(std.mem.indexOf(u8, out.message, "never downgraded") != null);
}

test "upgrade backend: a third-party package is looked up like any other; an explicit version is written" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"acme\", .repo = \"github.com/acme/labelle-acme\", .version = \"1.0.0\" } }";
    // A repo with no published release: say so, write nothing.
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.refuse, out.kind);
    try testing.expect(std.mem.indexOf(u8, out.message, "github.com/acme/labelle-acme") != null);

    const pinned = try planLatest(ar.a(), src, "1.1.0");
    try testing.expectEqual(Outcome.Kind.rewrite, pinned.kind);
    try testing.expectEqualStrings(try std.mem.replaceOwned(u8, ar.a(), src, "\"1.0.0\"", "\"1.1.0\""), pinned.content);
    // The package still names the backend (no `.backend` was invented).
    try testing.expectEqualStrings("acme", (try parse(ar.a(), pinned.content)).backendName());
}

test "upgrade backend: a local package is left alone, and refused with a version" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"local:../labelle-bgfx\", .version = \"0.30.0\" } }";
    try testing.expectEqual(Outcome.Kind.noop, (try planLatest(ar.a(), src, null)).kind);
    const r = try planLatest(ar.a(), src, "0.31.0");
    try testing.expectEqual(Outcome.Kind.refuse, r.kind);
    try testing.expectEqual(@as(u8, 2), r.code);
    try testing.expect(std.mem.indexOf(u8, r.message, "local checkout") != null);
}

test "upgrade backend: a pairing below the backend's core floor is refused with the floor's message, nothing written" {
    var ar = Arena.init();
    defer ar.deinit();
    // bgfx 0.21.0 on the core 2.0.0 line is coherent; the default bgfx
    // (>= 0.55.0) needs core >= 3.2.0 — a compile break.
    const explicit = ".{ .name = \"g\", .core_version = \"2.0.0\", .engine_version = \"3.0.0\", .gfx_version = \"2.0.0\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.21.0\" } }";
    const r = try planLatest(ar.a(), explicit, null);
    try testing.expectEqual(Outcome.Kind.refuse, r.kind);
    try testing.expectEqual(@as(u8, 2), r.code);
    try testing.expectEqualStrings("", r.content);
    // The floor's own diagnostic, verbatim, is the message's head.
    const v = (try version_floors.configBackendCoreFloorViolation(blk: {
        var c = try parse(ar.a(), explicit);
        c.backend_package.version = bgfx_default;
        break :blk c;
    })).?;
    var buf: [512]u8 = undefined;
    try testing.expect(std.mem.startsWith(u8, r.message, v.describe(&buf)));
    try testing.expect(std.mem.indexOf(u8, r.message, "requires labelle-core >= 3.2.0") != null);
    try testing.expect(std.mem.indexOf(u8, r.message, "upgrade core 3.2.0") != null);

    // An old project runs the same gate on the package it migrates to.
    const shorthand = ".{ .name = \"g\", .backend = .bgfx, .core_version = \"2.0.0\", .engine_version = \"3.0.0\", .gfx_version = \"2.0.0\" }";
    const s = try planLatest(ar.a(), shorthand, "0.26.0");
    try testing.expectEqual(Outcome.Kind.refuse, s.kind);
    try testing.expect(std.mem.indexOf(u8, s.message, "requires labelle-core >= 2.1.0") != null);
    // A version on the right side of that core floor is still refused: it
    // is below bgfx's minimum supported release (#986).
    const below_min = try planLatest(ar.a(), shorthand, "0.25.0");
    try testing.expectEqual(Outcome.Kind.refuse, below_min.kind);
    try testing.expect(std.mem.indexOf(u8, below_min.message, "labelle-bgfx 0.25.0 is below the minimum supported release 0.52.0") != null);
}

test "upgrade backend: bgfx 0.57.0 with labelle-android 0.10.0 is refused, nothing written (labelle-bgfx#303)" {
    var ar = Arena.init();
    defer ar.deinit();
    const old_android = ".{ .name = \"g\", .core_version = \"3.2.0\", .engine_version = \"6.2.2\", .gfx_version = \"3.0.0\", .assembler_version = \"0.144.0\", .plugins = .{ .{ .name = \"android\", .repo = \"github.com/labelle-toolkit/labelle-android\", .version = \"0.10.0\" } }, .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.56.0\" } }";
    const r = try planLatest(ar.a(), old_android, "0.57.0");
    try testing.expectEqual(Outcome.Kind.refuse, r.kind);
    try testing.expectEqual(@as(u8, 2), r.code);
    try testing.expectEqualStrings("", r.content);
    try testing.expect(std.mem.indexOf(u8, r.message, "requires labelle-android >= 0.11.0; got 0.10.0") != null);
    // A later bgfx names the rule's threshold, not the requested pin: any
    // version below 0.58.0 down to 0.57.0 trips the same floor.
    const later = try planLatest(ar.a(), old_android, "0.58.0");
    try testing.expectEqual(Outcome.Kind.refuse, later.kind);
    try testing.expect(std.mem.indexOf(u8, later.message, "choose a backend version below 0.57.0") != null);
    // The same project may stay on 0.56.0.
    try testing.expectEqual(Outcome.Kind.noop, (try planLatest(ar.a(), old_android, "0.56.0")).kind);
}

test "upgrade backend: a no-op still reports a pairing that is already below a floor" {
    var ar = Arena.init();
    defer ar.deinit();
    // bgfx 0.59.2 on core 2.0.0: nothing to write, but the project cannot build as it stands.
    const out = try planLatest(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }, .core_version = \"2.0.0\", .engine_version = \"3.0.0\", .gfx_version = \"2.0.0\" }", null);
    try testing.expectEqual(Outcome.Kind.noop, out.kind);
    try testing.expectEqual(@as(usize, 2), out.warnings.len);
    try testing.expect(std.mem.indexOf(u8, out.warnings[0], "already trips a floor") != null);
    try testing.expect(std.mem.indexOf(u8, out.warnings[0], "requires labelle-core >= 3.2.0") != null);
    // engine 3.0.0 is below its minimum supported release (#986).
    try testing.expect(std.mem.indexOf(u8, out.warnings[1], "labelle-engine 3.0.0 is below the minimum supported release 6.0.0") != null);
    // A coherent project's no-op is silent.
    const ok = try planLatest(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" } }", null);
    try testing.expectEqual(@as(usize, 0), ok.warnings.len);
}

test "upgrade backend: the curated-floor pairing is below the minimum supported release and refused (#986)" {
    var ar = Arena.init();
    defer ar.deinit();
    // bgfx 0.20.0 on core 1.28.0 trips only the curated backend/core floor,
    // but bgfx 0.20.0 is below the minimum supported release 0.52.0.
    const src = ".{ .name = \"g\", .core_version = \"1.28.0\", .engine_version = \"2.11.0\", .gfx_version = \"1.28.1\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.15.0\" } }";
    const out = try planLatest(ar.a(), src, "0.20.0");
    try testing.expectEqual(Outcome.Kind.refuse, out.kind);
    try testing.expectEqual(@as(u8, 2), out.code);
    try testing.expectEqualStrings("", out.content);
    try testing.expect(std.mem.indexOf(u8, out.message, "labelle-bgfx 0.20.0 is below the minimum supported release 0.52.0") != null);
    try testing.expect(std.mem.indexOf(u8, out.message, "pin labelle-bgfx 0.52.0 or newer") != null);
}

test "upgrade backend: a release above the minimum is written; an engine below its minimum only warns (#986)" {
    var ar = Arena.init();
    defer ar.deinit();
    const src = ".{ .name = \"g\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.59.2\" }, .core_version = \"4.0.0\", .engine_version = \"5.0.0\", .gfx_version = \"3.0.0\" }";
    const out = try planLatest(ar.a(), src, "0.59.0");
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    var found = false;
    for (out.warnings) |w| {
        if (std.mem.indexOf(u8, w, "labelle-engine 5.0.0 is below the minimum supported release 6.0.0") != null) found = true;
    }
    try testing.expect(found);
    // Below the minimum: refused, nothing written.
    const old = try planLatest(ar.a(), src, "0.51.0");
    try testing.expectEqual(Outcome.Kind.refuse, old.kind);
    try testing.expectEqualStrings("", old.content);
}

test "upgrade backend: idempotent — a second run is a no-op and leaves the bytes alone" {
    var ar = Arena.init();
    defer ar.deinit();
    const inputs = [_][]const u8{
        ".{\n    .name = \"g\",\n    .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" },\n}\n",
        ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.6.0\" } }",
        ".{ .name = \"g\", .core_version = \"3.2.0\", .engine_version = \"6.2.2\", .gfx_version = \"3.0.0\" }",
    };
    for (inputs) |src| {
        for ([_]?[]const u8{ null, "0.99.0" }) |req| {
            const once = try applied(ar.a(), src, req);
            const second = try planLatest(ar.a(), once, req);
            try testing.expectEqual(Outcome.Kind.noop, second.kind);
        }
    }
    // After pinning past the latest release, a bare `upgrade backend` does
    // not undo it either.
    const pinned = try applied(ar.a(), inputs[0], "0.99.0");
    try testing.expectEqual(Outcome.Kind.noop, (try planLatest(ar.a(), pinned, null)).kind);
}

test "upgrade backend: a non-semver version is refused" {
    var ar = Arena.init();
    defer ar.deinit();
    const r = try planLatest(ar.a(), ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" } }", "main");
    try testing.expectEqual(Outcome.Kind.refuse, r.kind);
    try testing.expect(std.mem.indexOf(u8, r.message, "not a semantic version") != null);
}

test "upgrade backend: versions are strict semver — 1.2.3.4, 1.2, v1.2.3 invalid; 1.2.3-rc.1 and +build written (#783)" {
    var ar = Arena.init();
    defer ar.deinit();
    const shorthand = ".{ .name = \"g\", .backend_package = .{ .name = \"null\", .repo = \"github.com/labelle-toolkit/labelle-null\", .version = \"0.5.0\" } }";
    const explicit = ".{ .name = \"g\", .backend_package = .{ .name = \"acme\", .repo = \"github.com/acme/labelle-acme\", .version = \"1.0.0\" } }";
    for ([_][]const u8{ shorthand, explicit }) |src| {
        for ([_][]const u8{ "1.2.3.4", "1.2", "v1.2.3", "1.2.3-", "01.2.3", "1_0.2.3", "1_0.2.3-rc.1" }) |bad| {
            const r = try planLatest(ar.a(), src, bad);
            errdefer std.debug.print("version '{s}' was not refused\n", .{bad});
            try testing.expectEqual(Outcome.Kind.refuse, r.kind);
            try testing.expectEqual(@as(u8, 2), r.code);
            try testing.expect(std.mem.indexOf(u8, r.message, "not a semantic version") != null);
        }
        // Valid semver with a suffix: written verbatim — the fetch path
        // fetches it as the `v`-prefixed tag of the same name.
        for ([_][]const u8{ "1.2.3-rc.1", "1.2.3+build.5", "1.2.3-rc.1+b" }) |pre| {
            const r = try planLatest(ar.a(), src, pre);
            errdefer std.debug.print("version '{s}' was not written\n", .{pre});
            try testing.expectEqual(Outcome.Kind.rewrite, r.kind);
            try testing.expectEqualStrings(pre, (try parse(ar.a(), r.content)).backend_package.version);
            const ref = try config.versionToGitRef(ar.a(), pre);
            try testing.expectEqualStrings(try ar.a().print("v{s}", .{pre}), ref);
        }
        // A plain release is still written.
        try testing.expectEqual(Outcome.Kind.rewrite, (try planLatest(ar.a(), src, "1.2.4")).kind);
    }
}

test "upgrade backend: a no-op judges a pre-release pin already in the file by its MAJOR.MINOR.PATCH" {
    var ar = Arena.init();
    defer ar.deinit();
    // A hand-edited bgfx 0.60.0-rc.1 (newer than the default, so a bare run
    // is a no-op) on core 2.0.0. As 0.60.0 it trips bgfx >= 0.55.0's
    // core >= 3.2.0 floor; unnormalised, the floor table would skip it.
    const src = ".{ .name = \"g\", .core_version = \"2.0.0\", .engine_version = \"3.0.0\", .gfx_version = \"2.0.0\", .backend_package = .{ .name = \"bgfx\", .repo = \"github.com/labelle-toolkit/labelle-bgfx\", .version = \"0.60.0-rc.1\" } }";
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.noop, out.kind);
    // Plus engine 3.0.0 below its minimum supported release (#986).
    try testing.expectEqual(@as(usize, 2), out.warnings.len);
    try testing.expect(std.mem.indexOf(u8, out.warnings[0], "already trips a floor") != null);
    try testing.expect(std.mem.indexOf(u8, out.warnings[0], "requires labelle-core >= 3.2.0") != null);
    // Mechanism: the floor table itself judges the raw pin (the same verdict
    // `generate` reaches), quoting it as written.
    const fv = (try version_floors.configBackendCoreFloorViolation(try parse(ar.a(), src))).?;
    try testing.expectEqualStrings("0.60.0-rc.1", fv.backend_version);
}

test "upgrade backend: a first-party .backend_package with no .version gets the latest release by a bare run" {
    var ar = Arena.init();
    defer ar.deinit();
    const src =
        \\.{
        \\    .name = "g",
        \\    .backend_package = .{
        \\        .name = "null",
        \\        .repo = "github.com/labelle-toolkit/labelle-null",
        \\    },
        \\}
    ;
    // Mechanism: the parser really does hand us "" for the omitted field.
    try testing.expectEqualStrings("", (try parse(ar.a(), src)).backend_package.version);
    const out = try planLatest(ar.a(), src, null);
    try testing.expectEqual(Outcome.Kind.rewrite, out.kind);
    try testing.expectEqualStrings(
        \\.{
        \\    .name = "g",
        \\    .backend_package = .{
        \\        .name = "null",
        \\        .repo = "github.com/labelle-toolkit/labelle-null",
        \\        .version = "
    ++ null_default ++
        \\",
        \\    },
        \\}
    , out.content);
    // ...and a second bare run is a no-op.
    try testing.expectEqual(Outcome.Kind.noop, (try planLatest(ar.a(), out.content, null)).kind);
}

test "upgrade backend: comments, strings and enum literals spelling the field are not matched" {
    var ar = Arena.init();
    defer ar.deinit();
    const src =
        \\.{
        \\    // .backend_package = .{ .name = "x", .version = "0.0.1" },
        \\    .name = ".backend_package = .{",
        \\    .backend_package = .{ .name = "null", .repo = "github.com/labelle-toolkit/labelle-null", .version = "0.6.0" },
        \\}
    ;
    const out = try planLatest(ar.a(), src, "0.7.0");
    try testing.expectEqualStrings(try std.mem.replaceOwned(u8, ar.a(), src, "\"0.6.0\"", "\"0.7.0\""), out.content);
}

test "a no-op upgrade says when the installed backend's manifest does not parse (#1052 review)" {
    var ar = std.heap.ArenaAllocator.init(testing.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "be");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "be/backend.manifest.v2.zon", .data = ".{ .manifest_version = 2, .oops" });
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const out = try planWith(a, ".{ .name = \"g\", .backend_package = .{ .name = \"acme\", .repo = \"local:be\", .version = \"\" } }", null, .{ .requires = .{ .installed = dir } });
    try testing.expectEqual(Outcome.Kind.noop, out.kind);
    try testing.expectEqual(@as(usize, 1), out.warnings.len);
    try testing.expect(std.mem.indexOf(u8, out.warnings[0], "were not checked") != null);
}
